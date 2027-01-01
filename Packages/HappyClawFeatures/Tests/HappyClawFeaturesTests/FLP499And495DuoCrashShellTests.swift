import CoreGraphics
import Foundation
import SwiftUI
import Testing
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

#if canImport(UIKit)
import UIKit
#endif

@Suite("FLP-499 / FLP-498 / FLP-495 · Duo crash guard, shell slimming & posture continuity")
struct FLP499And495DuoCrashShellTests {
    @Test("FLP-499: Unmeasured (0) and 466×678 Duo fold transients fail closed before mounting NavigationSplitView")
    func duoFoldTransientWidthThresholdRejectsSectionShell() {
        // Explicit nil containerWidth preserves legacy/non-UIKit behavior.
        #expect(HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: nil))
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: false, containerWidth: nil))

        // Initial unmeasured geometry (0) MUST fail closed so a 466×678 launch or shell reconstruction
        // with a stale `.regular` trait can never enter UISplitViewController._solveLayout before measurement.
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: 0))
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: false, containerWidth: 0))

        // Measured narrow Duo fold transient (466×678) immediately rejects NavigationSplitView.
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: 466))
        #expect(HCShellChromePolicy.navigation(isRegularWidth: true, containerWidth: 466) == .tabView)
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: 599.9))

        // Non-finite or negative widths reject NavigationSplitView safely.
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: .nan))
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: .infinity))
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: -10))

        // Initial measurement sequence: 0 (fail closed) -> 466 (stay compact) -> 951 (unfolded regular split).
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: 0))
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: 466))
        #expect(HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: 600))
        #expect(HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: 720))
        #expect(HCShellChromePolicy.usesSectionShell(isRegularWidth: true, containerWidth: 951))
        // Compact trait still stays compact even if a wider geometry arrives transiently.
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: false, containerWidth: 951))
    }

    @Test("FLP-499 (4th defense): UIKit NavigationSplitView resolves a single finite fixed column width without min/max range")
    func uikitSplitColumnWidthResolvesSingleFixedWidthAcrossDuoAndPad() {
        // Unfolded Duo portrait (720×810) -> 280pt fixed.
        let duoPortrait = ShellLayoutMetrics.resolve(
            size: CGSize(width: 720, height: 810),
            isRegularWidth: true,
            isiPadOnMac: false,
            previous: nil
        )
        #expect(duoPortrait.fixedUIKitSidebarWidth == 280)

        // Unfolded Duo landscape (951×669) -> 300pt fixed (avoids _solveLayout min..max loop on fold to 466×678).
        let duoLandscape = ShellLayoutMetrics.resolve(
            size: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isiPadOnMac: false,
            previous: nil
        )
        #expect(duoLandscape.fixedUIKitSidebarWidth == 300)

        // Full-size iPad landscape (1194×834) -> 320pt fixed.
        let iPadWide = ShellLayoutMetrics.resolve(
            size: CGSize(width: 1194, height: 834),
            isRegularWidth: true,
            isiPadOnMac: false,
            previous: nil
        )
        #expect(iPadWide.fixedUIKitSidebarWidth == 320)

        // iPad-on-Mac keeps its wider 340pt ideal.
        let macPad = ShellLayoutMetrics.resolve(
            size: CGSize(width: 960, height: 720),
            isRegularWidth: true,
            isiPadOnMac: true,
            previous: nil
        )
        #expect(macPad.fixedUIKitSidebarWidth == 340)

        // Interactive drag widths clamp cleanly into finite bounds; NaN/0 fall back to fixed default.
        let std = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: false)
        #expect(HCShellChromePolicy.fixedUIKitSidebarColumnWidth(sidebarWidth: std, interactiveWidth: 295.4) == 295)
        #expect(HCShellChromePolicy.fixedUIKitSidebarColumnWidth(sidebarWidth: std, interactiveWidth: 100) == std.min)
        #expect(HCShellChromePolicy.fixedUIKitSidebarColumnWidth(sidebarWidth: std, interactiveWidth: 900) == std.max)
        #expect(HCShellChromePolicy.fixedUIKitSidebarColumnWidth(sidebarWidth: std, containerWidth: 951, interactiveWidth: .nan) == 300)
        #expect(HCShellChromePolicy.fixedUIKitSecondarySplitColumnWidth == 300)
    }

    @Test("FLP-499: Sheet-embedded PlatformHubView never uses NavigationSplitView, preserves single-column routes below 640pt, and AgentsFeatureView gates split at 640pt")
    func embeddedPlatformHubNeverUsesSplitViewAndAgentsEnforces640Gate() {
        // Embedded Settings sheet: NEVER .splitView regardless of width or size class.
        for width: CGFloat in [0, 390, 466, 620, 639.9, 640, 720, 951, 1366, .nan, -1] {
            for regular in [false, true] {
                let mode = HCShellChromePolicy.platformHubLayoutMode(
                    isEmbeddedInSheet: true,
                    isRegularWidth: regular,
                    containerWidth: width
                )
                #expect(mode != .splitView, "Embedded PlatformHubView must never mount NavigationSplitView")
            }
        }
        // Embedded sheet switches between singleStack (< 640) and lightweight custom two-column (>= 640).
        #expect(HCShellChromePolicy.sheetTwoColumnSidebarWidth == 288)
        #expect(HCShellChromePolicy.platformHubLayoutMode(
            isEmbeddedInSheet: true, isRegularWidth: true, containerWidth: 466
        ) == .singleStack)
        #expect(HCShellChromePolicy.platformHubLayoutMode(
            isEmbeddedInSheet: true, isRegularWidth: true, containerWidth: 620
        ) == .singleStack)
        #expect(HCShellChromePolicy.platformHubLayoutMode(
            isEmbeddedInSheet: true, isRegularWidth: false, containerWidth: 640
        ) == .sheetCustomTwoColumn)
        #expect(HCShellChromePolicy.platformHubLayoutMode(
            isEmbeddedInSheet: true, isRegularWidth: true, containerWidth: 820
        ) == .sheetCustomTwoColumn)

        // Resolved two-column layout waits for measured width > 0 and keeps a 620pt regular sheet single-column
        // so opening Settings detail from compact into a 620pt regular window retains `platformPath`.
        #expect(HCShellChromePolicy.resolvedPlatformTwoColumnState(
            isEmbeddedInSheet: true, isRegularWidth: true, measuredWidth: 0
        ) == nil)
        #expect(HCShellChromePolicy.resolvedPlatformTwoColumnState(
            isEmbeddedInSheet: true, isRegularWidth: true, measuredWidth: 620
        ) == false)
        let keptIn620Sheet = HCAdaptiveNavigationPolicy.transitionPlatformState(
            toRegular: false,
            compactPath: [.voiceInput],
            splitSelection: .appearance,
            detailPath: []
        )
        #expect(keptIn620Sheet.compactPath == [.voiceInput])

        #expect(HCShellChromePolicy.resolvedPlatformTwoColumnState(
            isEmbeddedInSheet: true, isRegularWidth: true, measuredWidth: 720
        ) == true)
        let promotedIn720Sheet = HCAdaptiveNavigationPolicy.transitionPlatformState(
            toRegular: true,
            compactPath: [.voiceInput],
            splitSelection: .appearance,
            detailPath: []
        )
        #expect(promotedIn720Sheet.compactPath.isEmpty)
        #expect(promotedIn720Sheet.splitSelection == .voiceInput)

        // Popping back to Settings root in single-column clears stale splitSelection so reopening a
        // narrow sheet does not resurrect the dismissed destination.
        #expect(HCShellChromePolicy.syncedPlatformSelectionForSingleStackPath([.voiceInput]) == .voiceInput)
        #expect(HCShellChromePolicy.syncedPlatformSelectionForSingleStackPath([]) == .appearance)
        let reopenedNarrowAfterPop = HCAdaptiveNavigationPolicy.transitionPlatformState(
            toRegular: false,
            compactPath: [],
            splitSelection: HCShellChromePolicy.syncedPlatformSelectionForSingleStackPath([]),
            detailPath: []
        )
        #expect(reopenedNarrowAfterPop.compactPath.isEmpty)

        // Standalone PlatformHubView only uses NavigationSplitView when regular AND >= 640pt.
        #expect(HCShellChromePolicy.platformHubLayoutMode(
            isEmbeddedInSheet: false, isRegularWidth: true, containerWidth: 0
        ) == .singleStack)
        #expect(HCShellChromePolicy.platformHubLayoutMode(
            isEmbeddedInSheet: false, isRegularWidth: true, containerWidth: 466
        ) == .singleStack)
        #expect(HCShellChromePolicy.platformHubLayoutMode(
            isEmbeddedInSheet: false, isRegularWidth: false, containerWidth: 800
        ) == .singleStack)
        #expect(HCShellChromePolicy.platformHubLayoutMode(
            isEmbeddedInSheet: false, isRegularWidth: true, containerWidth: 640
        ) == .splitView)

        // AgentsFeatureView requires !embeddedInUnifiedSplit && isRegularWidth && width >= 640pt.
        #expect(HCShellChromePolicy.agentsUsesSingleStack(
            isRegularWidth: true, embeddedInUnifiedSplit: true, containerWidth: 951
        ))
        #expect(HCShellChromePolicy.agentsUsesSingleStack(
            isRegularWidth: true, embeddedInUnifiedSplit: false, containerWidth: 466
        ))
        #expect(HCShellChromePolicy.agentsUsesSingleStack(
            isRegularWidth: true, embeddedInUnifiedSplit: false, containerWidth: 0
        ))
        #expect(HCShellChromePolicy.agentsUsesSingleStack(
            isRegularWidth: true, embeddedInUnifiedSplit: false, containerWidth: 639.9
        ))
        #expect(HCShellChromePolicy.agentsUsesSingleStack(
            isRegularWidth: false, embeddedInUnifiedSplit: false, containerWidth: 800
        ))
        #expect(!HCShellChromePolicy.agentsUsesSingleStack(
            isRegularWidth: true, embeddedInUnifiedSplit: false, containerWidth: 640
        ))
    }

    @Test("FLP-498: Collapsed sidebar has zero 56pt rail and stationary frames have zero fold-transition veil")
    func collapsedRailZeroWidthAndZeroStationaryVeil() {
        #expect(HCShellChromePolicy.collapsedLeadingRailWidth == 0)
        #expect(HCDuoAdaptiveLayoutPolicy.collapsedIconRailWidth == 0)
        #expect(!HCShellChromePolicy.showsCollapsedLeadingRail(
            isRegularWidth: true, splitVisibility: .detailOnly, hasConfiguredVisibility: true
        ))

        // Floating top-leading expand button shows when collapsed at root, hides whenever the
        // active section pushes a secondary detail view (so native Back button is never covered).
        #expect(HCShellChromePolicy.showsCollapsedSidebarExpandButton(
            isSidebarCollapsed: true, activeDetailSection: .chat,
            chatDetailDepth: 0, agentsDetailDepth: 0, automationsDetailDepth: 0
        ))
        #expect(!HCShellChromePolicy.showsCollapsedSidebarExpandButton(
            isSidebarCollapsed: false, activeDetailSection: .chat,
            chatDetailDepth: 0, agentsDetailDepth: 0, automationsDetailDepth: 0
        ))
        #expect(!HCShellChromePolicy.showsCollapsedSidebarExpandButton(
            isSidebarCollapsed: true, activeDetailSection: .chat,
            chatDetailDepth: 1, agentsDetailDepth: 0, automationsDetailDepth: 0
        ))
        #expect(!HCShellChromePolicy.showsCollapsedSidebarExpandButton(
            isSidebarCollapsed: true, activeDetailSection: .agents,
            chatDetailDepth: 0, agentsDetailDepth: 1, automationsDetailDepth: 0
        ))
        #expect(!HCShellChromePolicy.showsCollapsedSidebarExpandButton(
            isSidebarCollapsed: true, activeDetailSection: .automations,
            chatDetailDepth: 0, agentsDetailDepth: 0, automationsDetailDepth: 1
        ))
        // Hidden stack depth in an inactive section does not hide the expand button on the active root.
        #expect(HCShellChromePolicy.showsCollapsedSidebarExpandButton(
            isSidebarCollapsed: true, activeDetailSection: .agents,
            chatDetailDepth: 1, agentsDetailDepth: 0, automationsDetailDepth: 1
        ))

        // Stationary frames (<= 0.01pt blur) or accessibility settings produce strictly 0 opacity.
        #expect(HCDuoAdaptiveLayoutPolicy.foldTransitionVeilOpacity(
            blurRadius: 0, reduceMotion: false, reduceTransparency: false
        ) == 0)
        #expect(HCDuoAdaptiveLayoutPolicy.foldTransitionVeilOpacity(
            blurRadius: 0.01, reduceMotion: false, reduceTransparency: false
        ) == 0)
        #expect(HCDuoAdaptiveLayoutPolicy.foldTransitionVeilOpacity(
            blurRadius: 4, reduceMotion: true, reduceTransparency: false
        ) == 0)
        #expect(HCDuoAdaptiveLayoutPolicy.foldTransitionVeilOpacity(
            blurRadius: 4, reduceMotion: false, reduceTransparency: true
        ) == 0)
        #expect(HCDuoAdaptiveLayoutPolicy.foldTransitionVeilOpacity(
            blurRadius: .nan, reduceMotion: false, reduceTransparency: false
        ) == 0)

        // Active fold transition produces bounded translucent veil opacity in (0, 0.45].
        let mid = HCDuoAdaptiveLayoutPolicy.foldTransitionVeilOpacity(
            blurRadius: 3, reduceMotion: false, reduceTransparency: false
        )
        let peak = HCDuoAdaptiveLayoutPolicy.foldTransitionVeilOpacity(
            blurRadius: 6, reduceMotion: false, reduceTransparency: false
        )
        #expect(mid > 0 && mid < peak)
        #expect(abs(peak - 0.45) < 0.001)
    }

    @Test("FLP-495: Regular work-item detail routes bridge to compact sheet presentation, stay visible outside Chat, and synchronize dismissal")
    func regularWorkItemRouteBridgesAcrossCompactAndRegular() {
        // 1. Folding regular -> compact translates pushed work-item route into `presentedWorkItemDetailID`.
        let folded = HCShellChromePolicy.transitionChatWorkItemRoute(
            toRegular: false,
            activeSection: .chat,
            chatDetailPath: [.workItem(id: "wi-42")],
            presentedWorkItemDetailID: nil
        )
        #expect(folded.chatDetailPath.isEmpty)
        #expect(folded.presentedWorkItemDetailID == "wi-42")

        // 2. Keeping it open in compact Chat and unfolding back restores the pushed regular detail route.
        let unfoldedOpen = HCShellChromePolicy.transitionChatWorkItemRoute(
            toRegular: true,
            activeSection: .chat,
            chatDetailPath: folded.chatDetailPath,
            presentedWorkItemDetailID: folded.presentedWorkItemDetailID
        )
        #expect(unfoldedOpen.chatDetailPath == [.workItem(id: "wi-42")])
        #expect(unfoldedOpen.presentedWorkItemDetailID == nil)

        // 3. Unfolding while viewing Agents/Automations/Settings with a work-item notification sheet open
        // keeps `presentedWorkItemDetailID` visible as a sheet instead of hiding it inside an inactive Chat stack.
        for nonChatTab: AppTab in [.agents, .automations, .platform] {
            let unfoldedOutsideChat = HCShellChromePolicy.transitionChatWorkItemRoute(
                toRegular: true,
                activeSection: nonChatTab,
                chatDetailPath: [],
                presentedWorkItemDetailID: "wi-notif"
            )
            #expect(unfoldedOutsideChat.chatDetailPath.isEmpty)
            #expect(unfoldedOutsideChat.presentedWorkItemDetailID == "wi-notif")
        }

        // 4. Dismissing the sheet in compact clears `presentedWorkItemDetailID`; unfolding never resurrects it.
        let unfoldedAfterDismiss = HCShellChromePolicy.transitionChatWorkItemRoute(
            toRegular: true,
            activeSection: .chat,
            chatDetailPath: [],
            presentedWorkItemDetailID: nil
        )
        #expect(unfoldedAfterDismiss.chatDetailPath.isEmpty)
        #expect(unfoldedAfterDismiss.presentedWorkItemDetailID == nil)

        // 5. Folding from Agents with foreground notification sheet B preserves B even if hidden Chat has A.
        let foldedOverAgentsWithForegroundB = HCShellChromePolicy.transitionChatWorkItemRoute(
            toRegular: false,
            activeSection: .agents,
            chatDetailPath: [.workItem(id: "wi-old-chat-A")],
            presentedWorkItemDetailID: "wi-foreground-B"
        )
        #expect(foldedOverAgentsWithForegroundB.chatDetailPath.isEmpty)
        #expect(foldedOverAgentsWithForegroundB.presentedWorkItemDetailID == "wi-foreground-B")

        // 6. Folding from Agents without foreground sheet does not resurrect hidden Chat work-item A.
        let foldedOverAgentsWithoutSheet = HCShellChromePolicy.transitionChatWorkItemRoute(
            toRegular: false,
            activeSection: .agents,
            chatDetailPath: [.workItem(id: "wi-old-chat-A")],
            presentedWorkItemDetailID: nil
        )
        #expect(foldedOverAgentsWithoutSheet.chatDetailPath.isEmpty)
        #expect(foldedOverAgentsWithoutSheet.presentedWorkItemDetailID == nil)

        // 7. Stale regular push arriving while compact is mounted bridges straight to the root sheet.
        let staleCompactPush = HCShellChromePolicy.transitionChatWorkItemRoute(
            toRegular: false,
            activeSection: .chat,
            chatDetailPath: [.workItem(id: "wi-99")],
            presentedWorkItemDetailID: nil
        )
        #expect(staleCompactPush.chatDetailPath.isEmpty)
        #expect(staleCompactPush.presentedWorkItemDetailID == "wi-99")
    }

    @MainActor
    @Test("FLP-495: SceneSession owns persistent rowUIState across posture transitions and resets on rebind")
    func sceneSessionRowUIStatePersistsAndResetsOnRebind() throws {
        let suite = "io.happyclaw.tests.flp495-row-ui-state.\(UUID().uuidString)"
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

        let initialStore = scene.rowUIState
        let codeKey = ChatRowUIStateStore.key(scope: "msg-42", part: "code:0")
        let detailsKey = ChatRowUIStateStore.key(scope: "msg-42", part: "details:0")
        initialStore.setCode(codeKey, true)
        initialStore.set(detailsKey, true)
        initialStore.setChoiceValue(ChatRowUIStateStore.key(scope: "msg-42", part: "view"), "preview")
        initialStore.codeScroll(codeKey).offset = 128

        #expect(scene.rowUIState === initialStore)
        #expect(scene.rowUIState.isCodeExpanded(codeKey, fingerprint: { nil }))
        #expect(scene.rowUIState.isOn(detailsKey))
        #expect(scene.rowUIState.codeScroll(codeKey).offset == 128)

        // Switching accounts / signing out via rebind clears old flags and installs a fresh store.
        scene.rebind(to: nil)
        #expect(scene.rowUIState !== initialStore)
        #expect(!initialStore.isOn(detailsKey), "Old store flags must be cleared before replacement")
        #expect(initialStore.count == 0 && initialStore.choiceCount == 0 && initialStore.codeScrollCount == 0)
        #expect(!scene.rowUIState.isOn(detailsKey))
        #expect(!scene.rowUIState.isCodeExpanded(codeKey, fingerprint: { nil }))
        #expect(scene.rowUIState.count == 0)
    }

    @MainActor
    @Test("FLP-495: Book Posture defers swap only for this window's text input/IME and gates Inspector sheet to Chat")
    func bookPostureDefersForTextInputIMEAndKeepsPostureForInspector() {
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: 2.0)
        let flat = HCDuoHingeState(status: .fullyOpen, angleRadians: .pi)

        // 1. Opening Inspector in Book Posture never flips `isBookPosture` to false.
        #expect(HCDuoAdaptiveLayoutPolicy.isBookPosture(
            posture: .wideRegular,
            hingeState: halfOpen,
            inspectorPresented: true,
            protectsInspectorSpace: true,
            forcedBookOverride: false
        ))
        #expect(HCDuoAdaptiveLayoutPolicy.regularInspectorPresentationMode(isBookPosture: true) == .sheetOverlay)
        #expect(HCDuoAdaptiveLayoutPolicy.regularInspectorPresentationMode(isBookPosture: false) == .trailingColumn)

        // Book Inspector sheet is strictly gated on activeDetailSection == .chat (never leaks over Agents/Automations).
        #expect(HCDuoAdaptiveLayoutPolicy.showsBookInspectorSheet(
            isBookPosture: true, activeDetailSection: .chat, inspectorPresented: true
        ))
        #expect(!HCDuoAdaptiveLayoutPolicy.showsBookInspectorSheet(
            isBookPosture: true, activeDetailSection: .agents, inspectorPresented: true
        ))
        #expect(!HCDuoAdaptiveLayoutPolicy.showsBookInspectorSheet(
            isBookPosture: true, activeDetailSection: .automations, inspectorPresented: true
        ))
        #expect(!HCDuoAdaptiveLayoutPolicy.showsBookInspectorSheet(
            isBookPosture: false, activeDetailSection: .chat, inspectorPresented: true
        ))

        // 2. Active text input / IME composition in this window defers posture swap; a sibling window commits freely.
        let windowA = HCDuoWindowModalProbeBox()
        let windowB = HCDuoWindowModalProbeBox()
        var windowATyping = true
        windowA.textInputActiveOverride = { windowATyping }
        windowB.textInputActiveOverride = { false }

        var committedA = false
        var committedB = false
        let desiredBook = HCDuoAdaptiveLayoutPolicy.isBookPosture(
            posture: .wideRegular, hingeState: halfOpen, forcedBookOverride: false
        )
        windowA.latestDesiredBookPosture = desiredBook
        windowB.latestDesiredBookPosture = desiredBook
        #expect(windowA.shouldDeferPostureSwap)
        #expect(!windowB.shouldDeferPostureSwap)
        committedA = windowA.resolvedNextPosture(currentBookPosture: committedA)
        committedB = windowB.resolvedNextPosture(currentBookPosture: committedB)
        #expect(!committedA, "Focused composer/IME in Window A must hold flat posture during slight hinge flex")
        #expect(committedB, "Typing in Window A must not block Window B's Book Posture transition")

        windowATyping = false
        committedA = windowA.resolvedNextPosture(currentBookPosture: committedA)
        #expect(committedA, "Blurring composer/IME immediately commits the latest desired Book Posture")

        // 3. Active IME composition also holds Book Posture until committed when unfolding back to flat.
        windowATyping = true
        windowA.latestDesiredBookPosture = HCDuoAdaptiveLayoutPolicy.isBookPosture(
            posture: .wideRegular, hingeState: flat, forcedBookOverride: false
        )
        #expect(windowA.shouldDeferPostureSwap)
        committedA = windowA.resolvedNextPosture(currentBookPosture: committedA)
        #expect(committedA, "Active IME Pinyin composition must not lose uncommitted text on posture flip")

        windowATyping = false
        #expect(!windowA.shouldDeferPostureSwap)
        committedA = windowA.resolvedNextPosture(currentBookPosture: committedA)
        #expect(!committedA, "Ending IME composition reconciles to flat posture cleanly")

        // 4. Steady hinge samples with no pending posture change short-circuit before probing the window tree.
        var probeCallCount = 0
        windowA.textInputActiveOverride = {
            probeCallCount += 1
            return false
        }
        windowA.latestDesiredBookPosture = committedA
        _ = windowA.resolvedNextPosture(currentBookPosture: committedA)
        #expect(probeCallCount == 0, "Steady hinge samples must skip window-wide responder/IME traversal")
    }
}
