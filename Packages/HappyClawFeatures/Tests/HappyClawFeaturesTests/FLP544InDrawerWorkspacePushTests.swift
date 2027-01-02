import Foundation
import SwiftUI
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

@Suite("FLP-544 · In-Drawer Single-Layer Liquid Glass Workspace Navigation Push")
struct FLP544InDrawerWorkspacePushTests {
    @Test("UIKit floating sidebar trigger pushes directly into NavigationStack without double-layer Menu")
    func floatingSidebarTriggerUsesDirectNavigationPushAndRightChevron() {
        let sidebarPush = HCWorkspaceScopeMenuPolicy.triggerInteraction(
            isSidebarColumn: true,
            supportsSidebarNavigationPush: true
        )
        #expect(sidebarPush == .directNavigationPush)
        #expect(HCWorkspaceScopeMenuPolicy.triggerDisclosureSymbolName(interaction: sidebarPush) == "chevron.right")

        // Compact iPhone top bar keeps native Menu + downward chevron.
        let compactBar = HCWorkspaceScopeMenuPolicy.triggerInteraction(
            isSidebarColumn: false,
            supportsSidebarNavigationPush: true
        )
        #expect(compactBar == .menu)
        #expect(HCWorkspaceScopeMenuPolicy.triggerDisclosureSymbolName(interaction: compactBar) == "chevron.down")

        // macOS standalone sidebar (no UIKit floating glass drawer) keeps native Menu + sheet manager.
        let macSidebar = HCWorkspaceScopeMenuPolicy.triggerInteraction(
            isSidebarColumn: true,
            supportsSidebarNavigationPush: false
        )
        #expect(macSidebar == .menu)
        #expect(HCWorkspaceScopeMenuPolicy.triggerDisclosureSymbolName(interaction: macSidebar) == "chevron.down")
    }

    @Test("Embedded workspace page enforces single-layer translucent sidebar surface while standalone sheet keeps insetGrouped cards")
    func workspaceSwitcherSurfacePolicyDistinguishesEmbeddedGlassFromSheet() {
        let embedded = HCWorkspaceScopeSwitcherSurfacePolicy.resolve(embeddedInNavigationStack: true)
        #expect(embedded == .embeddedGlassSidebar)
        #expect(embedded.usesPlainTranslucentListStyle == true)
        #expect(embedded.usesTransparentNavigationContainer == true)
        #expect(embedded.usesOpaqueGroupedCardRowBackground == false)
        #expect(embedded.hidesRowSeparators == true)
        #expect(embedded.hidesNavigationBar == true)
        #expect(embedded.navigationBarVisibility == .hidden)
        #expect(embedded.usesInlineHeaderAndSearchBar == true)
        #expect(embedded.usesNativeNavigationBarSearchable == false)
        #expect(embedded.preservesInteractivePopGesture == true)
        #expect(embedded.newWorkspaceSymbolName == "plus")
        #expect(embedded.navigationTitle == "工作区")

        let sheet = HCWorkspaceScopeSwitcherSurfacePolicy.resolve(embeddedInNavigationStack: false)
        #expect(sheet == .standaloneSheet)
        #expect(sheet.usesPlainTranslucentListStyle == false)
        #expect(sheet.usesTransparentNavigationContainer == false)
        #expect(sheet.usesOpaqueGroupedCardRowBackground == true)
        #expect(sheet.hidesRowSeparators == false)
        #expect(sheet.hidesNavigationBar == false)
        #expect(sheet.navigationBarVisibility == .visible)
        #expect(sheet.usesInlineHeaderAndSearchBar == false)
        #expect(sheet.usesNativeNavigationBarSearchable == true)
        #expect(sheet.preservesInteractivePopGesture == false)
        #expect(sheet.newWorkspaceSymbolName == "folder.badge.plus")
        #expect(sheet.navigationTitle == "切换工作区")
    }

    @Test("FLP-561: Embedded workspace inline header aligns pixel-for-pixel with root sidebar header and keeps interactive pop & inline search filtering intact")
    func embeddedWorkspaceInlineHeaderAlignmentInteractivePopAndSearchFiltering() {
        // Shared top header metrics keep root `[ ◧ 对话 > ⚟ ]` and pushed `< 工作区 +` strictly flush.
        #expect(HCSidebarHeaderMetrics.controlTargetSize == 44)
        #expect(HCSidebarHeaderMetrics.topPadding == 4)
        #expect(HCSidebarHeaderMetrics.bottomPadding == 2)
        #expect(HCSidebarHeaderMetrics.outerLeadingInset == 6)
        #expect(HCSidebarHeaderMetrics.outerTrailingInset == 6)

        // Interactive left-edge pop activates only when stack depth > 1 and neither transitioning nor presenting a modal.
        #expect(
            HCInteractivePopGesturePolicy.shouldBeginInteractivePop(
                viewControllerCount: 1,
                hasTransitionCoordinator: false,
                hasPresentedViewController: false
            ) == false
        )
        #expect(
            HCInteractivePopGesturePolicy.shouldBeginInteractivePop(
                viewControllerCount: 2,
                hasTransitionCoordinator: false,
                hasPresentedViewController: false
            ) == true
        )
        #expect(
            HCInteractivePopGesturePolicy.shouldBeginInteractivePop(
                viewControllerCount: 2,
                hasTransitionCoordinator: true,
                hasPresentedViewController: false
            ) == false
        )
        #expect(
            HCInteractivePopGesturePolicy.shouldBeginInteractivePop(
                viewControllerCount: 2,
                hasTransitionCoordinator: false,
                hasPresentedViewController: true
            ) == false
        )

        // Content interactive pop (iOS 26+) requires horizontal leading-to-trailing velocity and rejects vertical/reverse drags.
        #expect(
            HCInteractivePopGesturePolicy.shouldBeginContentInteractivePop(
                viewControllerCount: 2,
                hasTransitionCoordinator: false,
                hasPresentedViewController: false,
                velocityX: 220,
                velocityY: 40,
                isRightToLeft: false
            ) == true
        )
        #expect(
            HCInteractivePopGesturePolicy.shouldBeginContentInteractivePop(
                viewControllerCount: 2,
                hasTransitionCoordinator: false,
                hasPresentedViewController: false,
                velocityX: -220,
                velocityY: 20,
                isRightToLeft: false
            ) == false
        )
        #expect(
            HCInteractivePopGesturePolicy.shouldBeginContentInteractivePop(
                viewControllerCount: 2,
                hasTransitionCoordinator: false,
                hasPresentedViewController: false,
                velocityX: 80,
                velocityY: 200,
                isRightToLeft: false
            ) == false
        )
        #expect(
            HCInteractivePopGesturePolicy.shouldBeginContentInteractivePop(
                viewControllerCount: 2,
                hasTransitionCoordinator: false,
                hasPresentedViewController: false,
                velocityX: -220,
                velocityY: 30,
                isRightToLeft: true
            ) == true
        )

        // Inline search query filters workspace projection cleanly and resets when cleared.
        let wsHome = WorkspaceGroup(jid: "web:home", name: "HappyClaw Home", folder: "home", isHome: true)
        let wsGlass = WorkspaceGroup(jid: "web:glass", name: "iOS 26 Liquid Glass", folder: "glass")
        let candidates = [
            HCWorkspaceAttentionCandidate(workspace: wsHome, isArchived: false),
            HCWorkspaceAttentionCandidate(workspace: wsGlass, isArchived: false),
        ]
        let filtered = HCWorkspaceScopeSwitcherProjection(candidates: candidates, query: "Liquid")
        #expect(filtered.isSearching == true)
        #expect(filtered.groups.flatMap(\.workspaces).map(\.jid) == ["web:glass"])

        let cleared = HCWorkspaceScopeSwitcherProjection(candidates: candidates, query: "")
        #expect(cleared.isSearching == false)
        #expect(cleared.groups.flatMap(\.workspaces).map(\.jid) == ["web:home", "web:glass"])
    }

    @Test("In-drawer push dispatches scope/layout selections immediately before pop while deferring modal presentations")
    func navigationPushActionDispatchTimingGuardsModals() {
        let ws = WorkspaceGroup(jid: "web:demo", name: "Demo", folder: "demo")

        // In-drawer push: scope & layout switches apply immediately so the root list updates smoothly during pop.
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .select(.all), presentation: .navigationPush) == true)
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .select(.workspace(ws.jid)), presentation: .navigationPush) == true)
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .toolbar(.layoutToggle), presentation: .navigationPush) == true)

        // Modal-presenting actions defer until onDisappear so sheets never collide with navigation transitions.
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .toolbar(.newWorkspace), presentation: .navigationPush) == false)
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .toolbar(.inbox), presentation: .navigationPush) == false)
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .toolbar(.commandPalette), presentation: .navigationPush) == false)
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .toolbar(.workspaceFiles), presentation: .navigationPush) == false)
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .icon(ws), presentation: .navigationPush) == false)
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .session(ws.jid), presentation: .navigationPush) == false)

        // Standalone sheet always defers actions until sheet dismissal completes.
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .select(.all), presentation: .sheet) == false)
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .toolbar(.layoutToggle), presentation: .sheet) == false)
        #expect(HCWorkspaceScopeMenuPolicy.dispatchesImmediately(action: .toolbar(.newWorkspace), presentation: .sheet) == false)
    }
}
