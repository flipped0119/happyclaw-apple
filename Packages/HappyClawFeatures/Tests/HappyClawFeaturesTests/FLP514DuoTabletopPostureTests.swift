import CoreGraphics
import SwiftUI
import Testing
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
@testable import HappyClawFeatures
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@MainActor
@Observable
private final class FLP514PostureHarnessState {
    var isTabletopActive = false
    var todoOnAppearCount = 0
    var searchOnAppearCount = 0
    var lastTodoExpandedState: Bool?
    var triggerManualCollapse: (() -> Void)?
}

@Suite("FLP-514 Duo Tabletop Posture Host & Integration")
struct FLP514DuoTabletopPostureTests {
    @Test("Window geometry snapshot prefers window bounds over narrow detail columns to avoid landscape Book Posture conflict")
    func geometrySnapshotPrefersWindowBoundsOverDetailColumn() {
        // Inside landscape Book Posture / wide split view (951x669 window), the chat detail column
        // itself can be portrait-shaped (475x669). Resolving against windowSize must stay landscape.
        let landscapeDetailInBook = ChatTabletopGeometrySnapshot.resolve(
            windowSize: CGSize(width: 951, height: 669),
            fallbackContainerSize: CGSize(width: 475, height: 669)
        )
        #expect(landscapeDetailInBook.isMeasured)
        #expect(!landscapeDetailInBook.isPortraitWindow)
        #expect(
            !ChatTabletopPostureSupport.resolveActivePosture(
                supportsNativeSplit: true,
                isRegularWidth: true,
                geometry: landscapeDetailInBook,
                hingeState: HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2),
                hasActiveModal: false,
                currentTabletopPosture: false,
                forcedTabletopOverride: true
            )
        )

        // Unfolded portrait Duo (669x951) activates standard 12pt crease insets.
        let portraitDuo = ChatTabletopGeometrySnapshot.resolve(
            windowSize: CGSize(width: 669, height: 951),
            fallbackContainerSize: CGSize(width: 669, height: 951)
        )
        #expect(portraitDuo.isMeasured)
        #expect(portraitDuo.isPortraitWindow)
        #expect(!portraitDuo.usesCompactCreaseInset)
        #expect(portraitDuo.creaseInsets == HCDuoTabletopCreaseInsets(primaryBottom: 12, secondaryTop: 12))

        // Shorter portrait container (< 720pt) uses compact 8pt crease insets when falling back without window.
        let compactPortrait = ChatTabletopGeometrySnapshot.resolve(
            windowSize: nil,
            fallbackContainerSize: CGSize(width: 600, height: 680)
        )
        #expect(compactPortrait.isMeasured)
        #expect(compactPortrait.isPortraitWindow)
        #expect(compactPortrait.usesCompactCreaseInset)
        #expect(compactPortrait.creaseInsets == HCDuoTabletopCreaseInsets(primaryBottom: 8, secondaryTop: 8))

        // Unmeasured / invalid dimensions fail closed.
        let invalid = ChatTabletopGeometrySnapshot.resolve(
            windowSize: CGSize(width: CGFloat.nan, height: 951),
            fallbackContainerSize: .zero
        )
        #expect(invalid == .unmeasured)
        #expect(invalid.creaseInsets == .zero)
    }

    @Test("Posture resolution gates on native iOS 27.1+ split support, modal protection, and regular portrait geometry")
    func postureSupportGatesNativeCapabilityAndModals() {
        let portrait = ChatTabletopGeometrySnapshot.resolve(
            windowSize: CGSize(width: 669, height: 951),
            fallbackContainerSize: CGSize(width: 669, height: 951)
        )
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2)
        let flat = HCDuoHingeState(status: .fullyOpen, angleRadians: .pi)

        // iOS 26 / macOS (`supportsNativeSplit == false`) never activates Tabletop split.
        #expect(
            !ChatTabletopPostureSupport.resolveActivePosture(
                supportsNativeSplit: false,
                isRegularWidth: true,
                geometry: portrait,
                hingeState: halfOpen,
                hasActiveModal: false,
                currentTabletopPosture: false,
                forcedTabletopOverride: true
            )
        )

        // Native iOS 27.1+ activates on portrait unfolded half-open.
        #expect(
            ChatTabletopPostureSupport.resolveActivePosture(
                supportsNativeSplit: true,
                isRegularWidth: true,
                geometry: portrait,
                hingeState: halfOpen,
                hasActiveModal: false,
                currentTabletopPosture: false,
                forcedTabletopOverride: false
            )
        )

        // Active modal freezes transition both entering and exiting Tabletop Posture.
        #expect(
            !ChatTabletopPostureSupport.resolveActivePosture(
                supportsNativeSplit: true,
                isRegularWidth: true,
                geometry: portrait,
                hingeState: halfOpen,
                hasActiveModal: true,
                currentTabletopPosture: false,
                forcedTabletopOverride: false
            )
        )
        #expect(
            ChatTabletopPostureSupport.resolveActivePosture(
                supportsNativeSplit: true,
                isRegularWidth: true,
                geometry: portrait,
                hingeState: flat,
                hasActiveModal: true,
                currentTabletopPosture: true,
                forcedTabletopOverride: false
            )
        )
    }

    @Test("Safe area compensation prevents double-insetting and preserves crease clearance")
    func safeAreaCompensationAvoidsDoubleInsetting() {
        #expect(ChatTabletopSafeAreaCompensation.resolvedAdditionalInset(outerExpected: 98, uiKitActual: 0) == 98)
        #expect(ChatTabletopSafeAreaCompensation.resolvedAdditionalInset(outerExpected: 98, uiKitActual: 98) == 0)
        #expect(ChatTabletopSafeAreaCompensation.resolvedAdditionalInset(outerExpected: 98, uiKitActual: 54) == 44)
        #expect(ChatTabletopSafeAreaCompensation.resolvedAdditionalInset(outerExpected: 21, uiKitActual: 34) == 0)
        #expect(ChatTabletopSafeAreaCompensation.resolvedAdditionalInset(outerExpected: .nan, uiKitActual: 10) == 0)
    }

    @Test("Modal guard aggregates all chat, composer, scene, sidebar, and UIKit modal signals")
    func modalGuardCoversAllSources() {
        #expect(
            !ChatTabletopModalGuard.hasActiveModal(
                hasRowAction: false,
                isComposerModalPresented: false,
                hasSceneModal: false,
                hasSidebarModal: false,
                hasPresentedUIKitModal: false
            )
        )
        #expect(
            ChatTabletopModalGuard.hasActiveModal(
                hasRowAction: true,
                isComposerModalPresented: false,
                hasSceneModal: false,
                hasSidebarModal: false,
                hasPresentedUIKitModal: false
            )
        )
        #expect(
            ChatTabletopModalGuard.hasActiveModal(
                hasRowAction: false,
                isComposerModalPresented: true,
                hasSceneModal: false,
                hasSidebarModal: false,
                hasPresentedUIKitModal: false
            )
        )
        #expect(
            ChatTabletopModalGuard.hasActiveModal(
                hasRowAction: false,
                isComposerModalPresented: false,
                hasSceneModal: true,
                hasSidebarModal: false,
                hasPresentedUIKitModal: false
            )
        )
        #expect(
            ChatTabletopModalGuard.hasActiveModal(
                hasRowAction: false,
                isComposerModalPresented: false,
                hasSceneModal: false,
                hasSidebarModal: true,
                hasPresentedUIKitModal: false
            )
        )
        #expect(
            ChatTabletopModalGuard.hasActiveModal(
                hasRowAction: false,
                isComposerModalPresented: false,
                hasSceneModal: false,
                hasSidebarModal: false,
                hasPresentedUIKitModal: true
            )
        )
    }

    @Test("Tabletop deck expands GlassChatComposer to card at rest while non-tabletop mobile keeps 48pt capsule")
    @MainActor
    func tabletopDeckExpandsComposerWhileStandardMobileStaysCapsule() {
        let normalComposer = GlassChatComposer(
            isComposerFocused: .constant(false),
            isKeyboardActive: false,
            isTabletopDeck: false
        )
        let tabletopComposer = GlassChatComposer(
            isComposerFocused: .constant(false),
            isKeyboardActive: false,
            isTabletopDeck: true
        )

        #expect(tabletopComposer.keepsCardPresentationAtRest == true)
        #expect(
            HCComposerPresentation.resolve(
                isDesktop: tabletopComposer.keepsCardPresentationAtRest,
                focused: false,
                hasDraft: false,
                hasAttachments: false,
                hasQueuedItems: false,
                holdingCardAfterSend: false
            ) == .card
        )

        let expectedNormalCardAtRest = HCComposerPresentation.keepsCardAtRest(isMac: HCPlatform.isMac)
        #expect(normalComposer.keepsCardPresentationAtRest == expectedNormalCardAtRest)
        #expect(
            HCComposerPresentation.resolve(
                isDesktop: normalComposer.keepsCardPresentationAtRest,
                focused: false,
                hasDraft: false,
                hasAttachments: false,
                hasQueuedItems: false,
                holdingCardAfterSend: false
            ) == (expectedNormalCardAtRest ? .card : .capsule)
        )
    }

    @Test("Deferral probe preserves active text composition, IME, dictation, live modal state, and Book Posture mutual exclusion")
    @MainActor
    func deferralProbeHoldsSwapDuringTextInputIMEDictationAndLiveModalDismissal() {
        let probe = ChatTabletopDeferralProbeBox()
        let portrait = ChatTabletopGeometrySnapshot.resolve(
            windowSize: CGSize(width: 669, height: 951),
            fallbackContainerSize: CGSize(width: 669, height: 951)
        )
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2)
        let flat = HCDuoHingeState(status: .fullyOpen, angleRadians: .pi)

        var uiKitModalPresented = false
        var textInputOrIMEActive = false
        var shellBookActive = false
        var textProbeInvocations = 0
        probe.supportsNativeSplit = true
        probe.isRegularWidth = true
        probe.geometry = portrait
        probe.forcedTabletopOverride = false
        probe.modalPresentationOverride = { uiKitModalPresented }
        probe.textInputActiveOverride = {
            textProbeInvocations += 1
            return textInputOrIMEActive
        }
        probe.bookPostureActiveOverride = { shellBookActive }

        // Steady state (desired == current) short-circuits without running window text-input traversal.
        probe.hingeState = flat
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: false))
        #expect(textProbeInvocations == 0)

        // Active IME composition / text input defers entering Tabletop Posture.
        probe.hingeState = halfOpen
        textInputOrIMEActive = true
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: false))
        #expect(textProbeInvocations == 1)

        // Reconciles immediately once IME composition & text input end.
        textInputOrIMEActive = false
        #expect(probe.resolvedNextPosture(currentTabletopPosture: false))

        // Active voice dictation defers exiting Tabletop Posture so dictation is never cancelled mid-turn.
        probe.hingeState = flat
        probe.isVoiceDictationActive = true
        #expect(probe.resolvedNextPosture(currentTabletopPosture: true))
        probe.isVoiceDictationActive = false
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: true))

        // Focused composer defers swap until dismissed.
        probe.hingeState = halfOpen
        probe.isComposerFocused = true
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: false))
        probe.isComposerFocused = false
        #expect(probe.resolvedNextPosture(currentTabletopPosture: false))

        // Live probe state: SwiftUI modal clears while UIKit sheet animation finishes, then UIKit dismisses.
        probe.hingeState = flat
        probe.hasRowAction = true
        uiKitModalPresented = true
        #expect(probe.resolvedNextPosture(currentTabletopPosture: true))
        probe.hasRowAction = false
        #expect(probe.resolvedNextPosture(currentTabletopPosture: true))
        uiKitModalPresented = false
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: true))

        // Active ancestor Book Posture strictly blocks Tabletop and marks pending reconciliation until Book exits.
        probe.hingeState = halfOpen
        shellBookActive = true
        #expect(!probe.wantsTabletop)
        #expect(probe.hasPendingBookExclusionReconcile)
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: false))
        shellBookActive = false
        #expect(probe.wantsTabletop)
        #expect(!probe.hasPendingBookExclusionReconcile)
        #expect(probe.resolvedNextPosture(currentTabletopPosture: false))

        // Non-native platform (iOS 26 / macOS) never activates via production probe.
        probe.supportsNativeSplit = false
        #expect(!probe.wantsTabletop)
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: false))
    }

    @Test("Near-square hysteresis matches shell Book Posture and tracks window bounds changes even with portrait detail columns")
    @MainActor
    func nearSquareHysteresisAndWindowBoundsTrackingPreventConcurrentBookAndTabletop() {
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2)

        // Start in square/landscape regular window (800x800) with narrow portrait detail column (475x800).
        let square = ChatTabletopGeometrySnapshot.resolve(
            windowSize: CGSize(width: 800, height: 800),
            fallbackContainerSize: CGSize(width: 475, height: 800),
            previous: nil
        )
        #expect(square.posture == .wideRegular)
        #expect(!square.isPortraitWindow)

        // Resize window to 800x801 (within 16pt near-square hysteresis where shell stays in Book Posture):
        // Tabletop MUST stay wideRegular (matching shell) and NEVER activate alongside Book Posture.
        let nearSquarePortrait = ChatTabletopGeometrySnapshot.resolve(
            windowSize: CGSize(width: 800, height: 801),
            fallbackContainerSize: CGSize(width: 475, height: 801),
            previous: square
        )
        #expect(nearSquarePortrait.posture == .wideRegular)
        #expect(!nearSquarePortrait.isPortraitWindow)

        let probe = ChatTabletopDeferralProbeBox()
        probe.supportsNativeSplit = true
        probe.isRegularWidth = true
        probe.hingeState = halfOpen
        probe.geometry = nearSquarePortrait
        #expect(!probe.wantsTabletop)
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: false))

        // Once the window moves cleanly past the 16pt near-square deadband (800x830), even though the
        // sidebar detail column stayed portrait throughout, window-bounds resolution flips to tallRegular.
        let clearPortrait = ChatTabletopGeometrySnapshot.resolve(
            windowSize: CGSize(width: 800, height: 830),
            fallbackContainerSize: CGSize(width: 475, height: 830),
            previous: nearSquarePortrait
        )
        #expect(clearPortrait.posture == .tallRegular)
        #expect(clearPortrait.isStrictlyPortraitWindow)
        #expect(clearPortrait.isPortraitWindow)
        probe.geometry = clearPortrait
        #expect(probe.wantsTabletop)
        #expect(probe.resolvedNextPosture(currentTabletopPosture: false))

        // Reverse direction: resizing from portrait (800x830) to near-square LANDSCAPE (801x800,
        // width > height within 16pt hysteresis) MUST reject Tabletop immediately via real window orientation.
        let nearSquareLandscape = ChatTabletopGeometrySnapshot.resolve(
            windowSize: CGSize(width: 801, height: 800),
            fallbackContainerSize: CGSize(width: 475, height: 800),
            previous: clearPortrait
        )
        #expect(!nearSquareLandscape.isStrictlyPortraitWindow)
        #expect(!nearSquareLandscape.isPortraitWindow)
        probe.geometry = nearSquareLandscape
        #expect(!probe.wantsTabletop)
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: true))
    }

    @Test("Tabletop deck policy compacts line limit under software keyboard and expands text height at rest")
    func tabletopDeckPolicyCompactsLineLimitUnderKeyboardAndExpandsAtRest() {
        #expect(
            ChatTabletopDeckPolicy.composerLineLimit(
                isTabletopDeck: true,
                isKeyboardActive: true,
                isSoftwareKeyboardVisible: true,
                hasQueuedItems: false
            ) == 1 ... 4
        )
        #expect(
            ChatTabletopDeckPolicy.composerLineLimit(
                isTabletopDeck: true,
                isKeyboardActive: true,
                isSoftwareKeyboardVisible: true,
                hasQueuedItems: true
            ) == 1 ... 3
        )
        #expect(
            ChatTabletopDeckPolicy.composerLineLimit(
                isTabletopDeck: true,
                isKeyboardActive: false,
                isSoftwareKeyboardVisible: false,
                hasQueuedItems: false
            ) == 1 ... 8
        )
        // Non-tabletop keeps existing HCComposerLayoutPolicy bounds untouched.
        #expect(
            ChatTabletopDeckPolicy.composerLineLimit(
                isTabletopDeck: false,
                isKeyboardActive: true,
                isSoftwareKeyboardVisible: true,
                hasQueuedItems: false
            ) == HCComposerLayoutPolicy.composerLineLimit(isKeyboardActive: true, hasQueuedItems: false)
        )
        // Resting Tabletop deck gets spacious 64pt text area; keyboard-visible deck stays compact.
        #expect(
            ChatTabletopDeckPolicy.composerTextMinHeight(
                isTabletopDeck: true,
                isSoftwareKeyboardVisible: false,
                baseMinHeight: 40
            ) == ChatTabletopDeckPolicy.restingTextMinHeight
        )
        #expect(
            ChatTabletopDeckPolicy.composerTextMinHeight(
                isTabletopDeck: true,
                isSoftwareKeyboardVisible: true,
                baseMinHeight: 44
            ) == 44
        )
        #expect(
            ChatTabletopDeckPolicy.composerTextMinHeight(
                isTabletopDeck: false,
                isSoftwareKeyboardVisible: false,
                baseMinHeight: 40
            ) == 40
        )
    }

    @Test("Outer geometry metrics detect exact 1pt portrait and 720pt crease boundary crossings")
    func outerGeometryMetricsDetectsExactPortraitAndCreaseBoundaries() {
        // Crossing from 670x671 (portrait) to 671x670 (landscape) inside the same 64pt bucket MUST differ.
        let justPortrait = ChatTabletopOuterGeometryMetrics(
            macHeight: 0,
            containerSize: CGSize(width: 670, height: 671),
            safeTop: 54,
            safeBottom: 21
        )
        let justLandscape = ChatTabletopOuterGeometryMetrics(
            macHeight: 0,
            containerSize: CGSize(width: 671, height: 670),
            safeTop: 54,
            safeBottom: 21
        )
        #expect(justPortrait != justLandscape)
        #expect(justPortrait.isContainerPortrait && !justLandscape.isContainerPortrait)

        // Crossing 719pt -> 720pt crease height threshold inside the same 64pt bucket MUST differ.
        let belowCreaseThreshold = ChatTabletopOuterGeometryMetrics(
            macHeight: 0,
            containerSize: CGSize(width: 600, height: 719),
            safeTop: 54,
            safeBottom: 21
        )
        let atCreaseThreshold = ChatTabletopOuterGeometryMetrics(
            macHeight: 0,
            containerSize: CGSize(width: 600, height: 720),
            safeTop: 54,
            safeBottom: 21
        )
        #expect(belowCreaseThreshold != atCreaseThreshold)
        #expect(belowCreaseThreshold.isCompactCreaseHeight && !atCreaseThreshold.isCompactCreaseHeight)

        // Sub-bucket jitter within the same posture and crease band stays equal to avoid redraw churn.
        let steadyA = ChatTabletopOuterGeometryMetrics(
            macHeight: 0,
            containerSize: CGSize(width: 669, height: 951),
            safeTop: 54,
            safeBottom: 21
        )
        let steadyB = ChatTabletopOuterGeometryMetrics(
            macHeight: 0,
            containerSize: CGSize(width: 670, height: 950),
            safeTop: 54,
            safeBottom: 21
        )
        #expect(steadyA == steadyB)
    }

    @Test("Hoisted top banners preserve manual todo-plan collapse and prevent search .onAppear replay across Tabletop switches")
    @MainActor
    func hoistedTopBannersPreserveTodoCollapseAndAvoidSearchOnAppearReplayAcrossTabletopSwitches() throws {
        struct TodoStateProbe: View {
            let state: FLP514PostureHarnessState
            let summary: HCChatTodoPlanSummary
            @State private var expansion = HCChatTodoPlanExpansionState()

            var body: some View {
                let expanded = expansion.isExpanded(for: summary)
                Color.clear
                    .frame(height: 1)
                    .onAppear {
                        state.todoOnAppearCount += 1
                        state.lastTodoExpandedState = expanded
                        state.triggerManualCollapse = {
                            expansion.toggle(for: summary)
                            state.lastTodoExpandedState = expansion.isExpanded(for: summary)
                        }
                    }
                    .onChange(of: expanded) { _, newValue in
                        state.lastTodoExpandedState = newValue
                    }
            }
        }

        struct HoistedBannerHarnessView: View {
            let state: FLP514PostureHarnessState
            let store: AppStore
            let scene: SceneSession
            let summary: HCChatTodoPlanSummary

            var body: some View {
                ChatTabletopAdaptiveSurface(
                    isTabletopActive: state.isTabletopActive,
                    creaseInsets: HCDuoTabletopCreaseInsets(primaryBottom: 12, secondaryTop: 12),
                    outerTopSafeAreaInset: 54,
                    outerBottomSafeAreaInset: 21,
                    store: store,
                    scene: scene,
                    primaryTopPane: { AnyView(Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)) },
                    secondaryBottomDeck: { AnyView(Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)) },
                    standardContent: { AnyView(Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)) }
                )
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        TodoStateProbe(state: state, summary: summary)
                        ChatHoistedTopBannersStrip(
                            showsLiveTurn: false,
                            isKeyboardActive: false,
                            sessionKey: scene.activeSessionKey,
                            isSearchBarVisible: true,
                            searchBar: {
                                AnyView(
                                    Color.clear
                                        .frame(height: 36)
                                        .onAppear {
                                            state.searchOnAppearCount += 1
                                        }
                                )
                            }
                        )
                    }
                }
                .environment(store)
                .environment(scene)
            }
        }

        let suiteName = "io.happyclaw.flp514.hoisted-banners.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let store = env.enterDemoSession().store
        let scene = env.makeSceneSession(isMainWindow: true)
        defer { scene.disconnect() }

        let unfinishedTodos = [
            TodoItem(id: "1", content: "Inspect crease", status: "in_progress"),
            TodoItem(id: "2", content: "Verify stack budget", status: "pending")
        ]
        let summary = HCChatTodoPlanSummary(todos: unfinishedTodos)
        let harnessState = FLP514PostureHarnessState()

        let rootView = HoistedBannerHarnessView(
            state: harnessState,
            store: store,
            scene: scene,
            summary: summary
        )

        #if canImport(UIKit)
        let host = UIHostingController(rootView: rootView)
        host.view.frame = CGRect(x: 0, y: 0, width: 669, height: 951)
        host.beginAppearanceTransition(true, animated: false)
        host.view.layoutIfNeeded()
        host.endAppearanceTransition()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        #elseif canImport(AppKit)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 669, height: 951),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: rootView)
        host.frame = NSRect(x: 0, y: 0, width: 669, height: 951)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        #endif

        // Initial mount: unfinished todo starts expanded, search bar appears once.
        #expect(harnessState.todoOnAppearCount == 1)
        #expect(harnessState.searchOnAppearCount == 1)
        #expect(harnessState.lastTodoExpandedState == true)

        // User manually collapses the unfinished task plan.
        harnessState.triggerManualCollapse?()
        #expect(harnessState.lastTodoExpandedState == false)

        // Enter Tabletop Posture and force layout pass.
        harnessState.isTabletopActive = true
        #if canImport(UIKit)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        #elseif canImport(AppKit)
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        #endif
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        // Neither banner unmounted: manual collapse survives and search .onAppear did NOT replay.
        #expect(harnessState.todoOnAppearCount == 1)
        #expect(harnessState.searchOnAppearCount == 1)
        #expect(harnessState.lastTodoExpandedState == false)

        // Exit Tabletop Posture back to standard layout: still zero unmount/replay.
        harnessState.isTabletopActive = false
        #if canImport(UIKit)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        #elseif canImport(AppKit)
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        #endif
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        #expect(harnessState.todoOnAppearCount == 1)
        #expect(harnessState.searchOnAppearCount == 1)
        #expect(harnessState.lastTodoExpandedState == false)
    }

    @Test("Scroll preserver retains live search-jump anchor and unseen count across Tabletop surface remount")
    @MainActor
    func scrollPreserverRetainsSearchJumpAnchorAndUnseenCountAcrossTabletopRemount() {
        @MainActor
        final class StubViewportAdapter: ChatListViewportAdapter {
            var topVisibleMessageId: String?
            var scrolledToMessageIds: [String] = []
            var scrollToBottomCalls = 0
            var distanceFromBottom: CGFloat? = 320
            var measuredContentHeight: Int? = 2400
            var viewportOverlapsContent: Bool? = true
            var hasVisibleRows = true
            var cancelPendingCommandsCount = 0
            var restoredGaps: [(gap: CGFloat, fallback: String?)] = []

            func scrollToBottom(animated: Bool) { scrollToBottomCalls += 1 }
            func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool) {
                scrolledToMessageIds.append(messageId)
            }
            func rebuildSurface() -> Bool { false }
            func isOnScreen(_ messageId: String) -> Bool { topVisibleMessageId == messageId }
            func isAnchorAligned(_ messageId: String) -> Bool { topVisibleMessageId == messageId }
            func topVisibleId(in messages: [ChatMessage]) -> String? { topVisibleMessageId }
            func restoreSavedGap(_ savedGap: CGFloat, fallbackAnchorID: String?) -> Bool {
                restoredGaps.append((savedGap, fallbackAnchorID))
                return true
            }
            func cancelPendingCommands() { cancelPendingCommandsCount += 1 }
            func resetMeasurements() {}
        }

        let sessionKey = "web:home#main"
        let messages: [ChatMessage] = (1 ... 20).map { idx in
            ChatMessage(
                id: "msg-\(idx)",
                chatJid: "web:home",
                sender: "assistant",
                senderName: "Assistant",
                content: "Message \(idx)",
                timestamp: "2027-01-01T00:00:\(String(format: "%02d", idx))Z",
                isFromMe: true
            )
        }
        var rememberedAnchors: [String: String] = [:]
        let adapter = StubViewportAdapter()
        let scroll = ChatScrollController()
        scroll.attach(adapter)
        scroll.environment = ChatScrollEnvironment(
            messages: { messages },
            activeSessionKey: { sessionKey },
            hasTrailingNonMessageContent: { false },
            isStreaming: { false },
            initialPlacement: { key in
                if let id = rememberedAnchors[key] {
                    return .anchor(messageId: id)
                }
                return .bottom
            },
            rememberAnchor: { id, key in
                if let id { rememberedAnchors[key] = id } else { rememberedAnchors.removeValue(forKey: key) }
            },
            messagesForSession: { _ in messages },
            reduceMotion: { true }
        )

        // Initial mount lands on bottom; then user jumps to older search hit msg-12 and receives 3 new messages.
        scroll.mount(sessionKey: sessionKey)
        adapter.topVisibleMessageId = "msg-12"
        scroll.perform(.searchJump(messageId: "msg-12"))
        scroll.noteUnseenMessages(3)
        #expect(!scroll.followLatch.isFollowing)
        #expect(scroll.unseenCount == 3)
        #expect(scroll.hasUnseenBottomContent)

        // Nil session guard is a clean no-op.
        ChatTabletopScrollPreserver.prepareForPostureSwap(scroll: scroll, activeSessionKey: nil)
        #expect(scroll.pendingRecoveryRemount == nil)

        // Prepare for Tabletop posture swap and simulate the remounted message surface calling mount.
        adapter.scrolledToMessageIds.removeAll()
        ChatTabletopScrollPreserver.prepareForPostureSwap(scroll: scroll, activeSessionKey: sessionKey)
        #expect(rememberedAnchors[sessionKey] == "msg-12")
        #expect(scroll.pendingRecoveryRemount == .anchor)

        scroll.mount(sessionKey: sessionKey)
        #expect(scroll.unseenCount == 3)
        #expect(scroll.hasUnseenBottomContent)
        #expect(!scroll.followLatch.isFollowing)
        #expect(adapter.scrolledToMessageIds.contains("msg-12"))

        // Active user drag, anchor restore, and in-flight search jump defer Tabletop swap until settled.
        let portrait = ChatTabletopGeometrySnapshot.resolve(
            windowSize: CGSize(width: 669, height: 951),
            fallbackContainerSize: CGSize(width: 669, height: 951)
        )
        let probe = ChatTabletopDeferralProbeBox()
        probe.supportsNativeSplit = true
        probe.isRegularWidth = true
        probe.geometry = portrait
        probe.hingeState = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2)

        var jumpDeadline: ContinuousClock.Instant? = nil
        let fixedNow = ContinuousClock.now
        probe.scrollTransitionActiveProbe = {
            ChatTabletopScrollPreserver.isScrollTransitionInFlight(
                scroll: scroll,
                searchJumpInFlightUntil: jumpDeadline,
                now: fixedNow
            )
        }

        // 1. Active user scroll drag far from bottom defers entering Tabletop and reconciles when idle.
        scroll.syncBottomState(distanceFromBottom: 320, isStranded: false)
        scroll.handle(.scrollPhaseChanged(old: .idle, new: .interacting))
        #expect(ChatTabletopScrollPreserver.isScrollTransitionInFlight(scroll: scroll, searchJumpInFlightUntil: nil, now: fixedNow))
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: false))

        // Active shell Book Posture MUST immediately exit Tabletop even while scrolling is in flight
        // AND `prepareForPostureSwap` must clean up outgoing drag/pending commands so `isUserScrolling`
        // never gets stuck true on the remounted surface.
        probe.bookPostureActiveOverride = { true }
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: true))
        probe.bookPostureActiveOverride = nil

        let cancelBefore = adapter.cancelPendingCommandsCount
        scroll.pendingRecoveryRemount = nil
        _ = ChatTabletopScrollPreserver.prepareForPostureSwap(
            scroll: scroll,
            adapter: adapter,
            activeSessionKey: sessionKey
        )
        #expect(!scroll.isUserScrolling)
        #expect(adapter.cancelPendingCommandsCount == cancelBefore + 1)
        #expect(!scroll.followLatch.isFollowing)

        // 2. Active search-jump settle window defers swap until deadline elapses.
        jumpDeadline = fixedNow + .milliseconds(ChatScrollController.jumpSettleDelayMs)
        #expect(ChatTabletopScrollPreserver.isScrollTransitionInFlight(scroll: scroll, searchJumpInFlightUntil: jumpDeadline, now: fixedNow))
        #expect(!probe.resolvedNextPosture(currentTabletopPosture: false))
        jumpDeadline = nil

        // 3. Long multi-part message search match preserves the exact matched part (> 0) across remount.
        let longBody = Array(repeating: String(repeating: "Alpha paragraph content. ", count: 40), count: 4).joined(separator: "\n\n")
            + "\n\nUniqueDeepNeedleTargetInLaterPart"
        let longMessage = ChatMessage(
            id: "msg-long",
            chatJid: "web:home",
            sender: "assistant",
            senderName: "Assistant",
            content: longBody,
            timestamp: "2027-01-01T00:00:21Z",
            isFromMe: true
        )
        let expectedPart = ChatCollectionLayoutInput.searchHitPart(in: longMessage, query: "UniqueDeepNeedleTargetInLaterPart")
        #expect(expectedPart > 0)
        rememberedAnchors[sessionKey] = "msg-long"
        adapter.topVisibleMessageId = "msg-long"
        adapter.distanceFromBottom = 1420
        scroll.pendingRecoveryRemount = nil
        let restoredPart = ChatTabletopScrollPreserver.prepareForPostureSwap(
            scroll: scroll,
            adapter: adapter,
            activeSessionKey: sessionKey,
            isSearchBarVisible: true,
            searchQuery: "UniqueDeepNeedleTargetInLaterPart",
            activeSearchMatchMessageId: "msg-long",
            messages: [longMessage],
            fallbackAnchorId: "msg-long"
        )
        #expect(
            restoredPart == ChatTabletopScrollRestorePlan(
                sessionKey: sessionKey,
                target: .searchMatchPart(messageId: "msg-long", part: expectedPart)
            )
        )

        // 4. Mid-message reading inside a long reply WITHOUT search open preserves exact distanceFromBottom
        //    so remount restores the reader's internal offset via `landAfterRebuild(.directOffset)`.
        adapter.topVisibleMessageId = "msg-long"
        rememberedAnchors[sessionKey] = "msg-long"
        adapter.distanceFromBottom = 1420
        adapter.restoredGaps.removeAll()
        scroll.pendingRecoveryRemount = nil
        let midLongPlan = ChatTabletopScrollPreserver.prepareForPostureSwap(
            scroll: scroll,
            adapter: adapter,
            activeSessionKey: sessionKey,
            isSearchBarVisible: false,
            messages: [longMessage]
        )
        #expect(
            midLongPlan == ChatTabletopScrollRestorePlan(
                sessionKey: sessionKey,
                target: .savedGap(gap: 1420, fallbackAnchorId: "msg-long")
            )
        )
        if case let .savedGap(gap, fallback)? = midLongPlan?.target {
            scroll.landAfterRebuild(reanchor: true, plan: .directOffset(gap: gap, fallbackAnchorID: fallback))
        }
        #expect(adapter.restoredGaps.last?.gap == 1420)
        #expect(adapter.restoredGaps.last?.fallback == "msg-long")

        // If the user scrolled away from the search hit to another message, preserve that message's
        // savedGap instead of snapping back to the search hit.
        adapter.topVisibleMessageId = "msg-5"
        rememberedAnchors[sessionKey] = "msg-5"
        adapter.distanceFromBottom = 640
        scroll.pendingRecoveryRemount = nil
        let scrolledAwayPlan = ChatTabletopScrollPreserver.prepareForPostureSwap(
            scroll: scroll,
            adapter: adapter,
            activeSessionKey: sessionKey,
            isSearchBarVisible: true,
            searchQuery: "UniqueDeepNeedleTargetInLaterPart",
            activeSearchMatchMessageId: "msg-long",
            messages: [longMessage],
            fallbackAnchorId: "msg-long"
        )
        #expect(
            scrolledAwayPlan == ChatTabletopScrollRestorePlan(
                sessionKey: sessionKey,
                target: .savedGap(gap: 640, fallbackAnchorId: "msg-5")
            )
        )

        // Unmeasured fallback anchor preserves active search target when topVisibleId is momentarily nil.
        rememberedAnchors.removeAll()
        adapter.topVisibleMessageId = nil
        scroll.pendingRecoveryRemount = nil
        ChatTabletopScrollPreserver.prepareForPostureSwap(
            scroll: scroll,
            activeSessionKey: sessionKey,
            fallbackAnchorId: "msg-12"
        )
        #expect(rememberedAnchors[sessionKey] == "msg-12")
        #expect(scroll.pendingRecoveryRemount == .anchor)

        // When following bottom, posture swap preserves bottom-follow intent and clears stale anchor.
        scroll.perform(.followBottom)
        scroll.pendingRecoveryRemount = nil
        adapter.scrollToBottomCalls = 0
        ChatTabletopScrollPreserver.prepareForPostureSwap(scroll: scroll, activeSessionKey: sessionKey)
        #expect(rememberedAnchors[sessionKey] == nil)
        #expect(scroll.pendingRecoveryRemount == .bottom)

        scroll.mount(sessionKey: sessionKey)
        #expect(scroll.followLatch.isFollowing)
        #expect(adapter.scrollToBottomCalls > 0)
    }

    #if canImport(UIKit)
    @Test("Detaching floating dock bridge for Tabletop zeroes bottom overlap and restores it upon exit")
    @MainActor
    func floatingDockBridgeZeroesOverlapInTabletopAndRestoresOnExit() {
        let bridge = ChatFeatureView.ChatFloatingDockInsetBridge()
        var reportedOverlaps: [CGFloat] = []
        bridge.onOverlapChangedForSwiftUI = { reportedOverlaps.append($0) }

        bridge.updateListMaxY(951)
        bridge.updateDockMinY(879)
        #expect(bridge.currentOverlap == 72)

        bridge.setDetachedForTabletop(true)
        #expect(bridge.currentOverlap == 0)
        #expect(reportedOverlaps.last == 0)

        bridge.setDetachedForTabletop(false)
        #expect(bridge.currentOverlap == 72)
        #expect(reportedOverlaps.last == 72)
    }

    #if compiler(>=6.4)
    @Test("ChatTabletopArrangementController configures vertical split axis, keyboard isolation, and crease insets")
    @MainActor
    func tabletopArrangementControllerConfiguresVerticalSplitAndInsets() {
        guard #available(iOS 27.1, *) else { return }
        let controller = ChatTabletopArrangementController(
            primary: AnyView(Text("Messages")),
            secondary: AnyView(Text("Composer"))
        )
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 669, height: 951)
        controller.applyInsets(
            crease: HCDuoTabletopCreaseInsets(primaryBottom: 12, secondaryTop: 12),
            outerTopSafeArea: 60,
            outerBottomSafeArea: 21
        )
        controller.view.layoutIfNeeded()

        #expect(controller.viewController(for: .primary) === controller.primaryHost)
        #expect(controller.viewController(for: .secondary) === controller.secondaryHost)
        #expect(controller.state(for: .primary)?.splitAxis == .vertical)
        #expect(controller.primaryHost.safeAreaRegions == [.container])
        #expect(controller.secondaryHost.safeAreaRegions == .all)
        #expect(controller.primaryHost.additionalSafeAreaInsets.bottom == 12)
        #expect(controller.secondaryHost.additionalSafeAreaInsets.top == 12)
        #expect(controller.primaryHost.additionalSafeAreaInsets.top == 60)
        #expect(controller.secondaryHost.additionalSafeAreaInsets.bottom == 21)
    }
    #endif
    #endif
}
