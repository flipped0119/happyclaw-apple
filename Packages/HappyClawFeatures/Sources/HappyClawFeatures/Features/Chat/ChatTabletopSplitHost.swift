import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawFeatureSupport
#if canImport(UIKit)
import UIKit
#endif

extension EnvironmentValues {
    /// True strictly inside the upright upper `.primary` reading pane of Duo Tabletop Posture
    /// so `ChatCollectionSurfaceView` / `ChatSwiftUISurfaceView` respect the bottom crease safe area.
    @Entry var hcChatTabletopPrimaryPane = false
}

/// Quantized geometry snapshot driving Tabletop Posture eligibility without per-pixel redraws.
///
/// Prefers the enclosing scene `UIWindow` bounds and shares `HCDuoAdaptiveLayoutPolicy.quantizedPosture`
/// (16pt near-square hysteresis) with the shell so landscape Book Posture and wide split-view detail
/// columns never conflict with portrait Tabletop Posture.
struct ChatTabletopGeometrySnapshot: Equatable, Sendable {
    let isMeasured: Bool
    let isStrictlyPortraitWindow: Bool
    let posture: HCDuoWindowPosture
    let usesCompactCreaseInset: Bool

    /// Requires BOTH real portrait window geometry (`height > width`, so landscape/square windows
    /// can never enter Tabletop) AND shell-aligned `.tallRegular` quantized posture (so near-square
    /// windows where the shell retains Book Posture never conflict).
    var isPortraitWindow: Bool { isMeasured && isStrictlyPortraitWindow && posture == .tallRegular }

    static let unmeasured = ChatTabletopGeometrySnapshot(
        isMeasured: false, isStrictlyPortraitWindow: false, posture: .compact, usesCompactCreaseInset: false
    )

    static func resolve(
        windowSize: CGSize?,
        fallbackContainerSize: CGSize,
        previous: Self? = nil
    ) -> Self {
        let effective: CGSize
        if let windowSize,
           windowSize.width.isFinite, windowSize.height.isFinite,
           windowSize.width > 0, windowSize.height > 0 {
            effective = windowSize
        } else {
            effective = fallbackContainerSize
        }
        guard effective.width.isFinite, effective.height.isFinite,
              effective.width > 0, effective.height > 0 else {
            return .unmeasured
        }
        let previousPosture = previous?.isMeasured == true ? previous?.posture : nil
        let quantized = HCDuoAdaptiveLayoutPolicy.quantizedPosture(
            size: effective, isRegularWidth: true, previous: previousPosture
        )
        return Self(
            isMeasured: true,
            isStrictlyPortraitWindow: effective.height > effective.width,
            posture: quantized,
            usesCompactCreaseInset: effective.height < HCDuoTabletopPosturePolicy.standardCreaseHeightThreshold
        )
    }

    var representativeSize: CGSize {
        guard isMeasured else { return .zero }
        if isPortraitWindow {
            return CGSize(width: 600, height: usesCompactCreaseInset ? 680 : 951)
        }
        return CGSize(width: 951, height: 669)
    }

    var creaseInsets: HCDuoTabletopCreaseInsets {
        guard isMeasured else { return .zero }
        return HCDuoTabletopPosturePolicy.creaseInsets(
            isTabletopPosture: true, containerHeight: representativeSize.height
        )
    }
}

/// Quantized geometry observation key for `ChatFeatureView`'s outer `.onGeometryChange`.
/// Tracks 64pt buckets PLUS exact portrait (`height > width`) and 720pt crease-band boundaries.
struct ChatTabletopOuterGeometryMetrics: Equatable, Sendable {
    let macHeight: CGFloat
    let widthBucket: Int
    let heightBucket: Int
    let isContainerPortrait: Bool
    let isCompactCreaseHeight: Bool
    let containerSize: CGSize
    let safeTop: CGFloat
    let safeBottom: CGFloat

    init(macHeight: CGFloat, containerSize: CGSize, safeTop: CGFloat, safeBottom: CGFloat) {
        let w = containerSize.width
        let h = containerSize.height
        let finite = w.isFinite && h.isFinite && w > 0 && h > 0
        self.macHeight = macHeight
        self.widthBucket = finite ? Int((w / 64).rounded()) : 0
        self.heightBucket = finite ? Int((h / 64).rounded()) : 0
        self.isContainerPortrait = finite && h > w
        self.isCompactCreaseHeight = finite && h < HCDuoTabletopPosturePolicy.standardCreaseHeightThreshold
        self.containerSize = containerSize
        self.safeTop = safeTop.isFinite ? safeTop.rounded() : 0
        self.safeBottom = safeBottom.isFinite ? safeBottom.rounded() : 0
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.macHeight == rhs.macHeight
            && lhs.widthBucket == rhs.widthBucket
            && lhs.heightBucket == rhs.heightBucket
            && lhs.isContainerPortrait == rhs.isContainerPortrait
            && lhs.isCompactCreaseHeight == rhs.isCompactCreaseHeight
            && lhs.safeTop == rhs.safeTop
            && lhs.safeBottom == rhs.safeBottom
    }
}

/// Zero-double-insetting safe-area delta for full-bleed `UIArrangementViewController` hosting.
enum ChatTabletopSafeAreaCompensation: Sendable {
    static func resolvedAdditionalInset(outerExpected: CGFloat, uiKitActual: CGFloat) -> CGFloat {
        let expected = outerExpected.isFinite ? max(0, outerExpected) : 0
        let actual = uiKitActual.isFinite ? max(0, uiKitActual) : 0
        return max(0, expected - actual)
    }
}

/// Aggregates modal, text-composition, and dictation signals that hold Tabletop Posture steady
/// until dismissed or finished so swapping containers never loses marked IME text or dictation.
enum ChatTabletopModalGuard: Sendable {
    static func hasActiveModal(
        hasRowAction: Bool,
        isComposerModalPresented: Bool,
        hasSceneModal: Bool,
        hasSidebarModal: Bool,
        hasPresentedUIKitModal: Bool,
        isVoiceDictationActive: Bool = false,
        isTextInputOrIMEActive: Bool = false,
        isScrollTransitionActive: Bool = false
    ) -> Bool {
        hasRowAction || isComposerModalPresented || hasSceneModal || hasSidebarModal
            || hasPresentedUIKitModal || isVoiceDictationActive || isTextInputOrIMEActive
            || isScrollTransitionActive
    }
}

/// Sizing rules for the dedicated lower Tabletop input deck (spacious at rest, compact under keyboard).
enum ChatTabletopDeckPolicy: Sendable {
    static let restingTextMinHeight: CGFloat = 64

    static func composerLineLimit(
        isTabletopDeck: Bool,
        isKeyboardActive: Bool,
        isSoftwareKeyboardVisible: Bool,
        hasQueuedItems: Bool
    ) -> ClosedRange<Int> {
        if isTabletopDeck && isSoftwareKeyboardVisible {
            return hasQueuedItems ? 1 ... 3 : 1 ... 4
        }
        return HCComposerLayoutPolicy.composerLineLimit(
            isKeyboardActive: isKeyboardActive, hasQueuedItems: hasQueuedItems
        )
    }

    static func composerTextMinHeight(
        isTabletopDeck: Bool,
        isSoftwareKeyboardVisible: Bool,
        baseMinHeight: CGFloat
    ) -> CGFloat {
        guard isTabletopDeck && !isSoftwareKeyboardVisible else { return baseMinHeight }
        return max(baseMinHeight, restingTextMinHeight)
    }
}

/// Feature-level capability and posture resolution bridge for `ChatFeatureView`.
enum ChatTabletopPostureSupport: Sendable {
    static var supportsNativeVerticalSplit: Bool {
        #if canImport(UIKit) && compiler(>=6.4)
        if #available(iOS 27.1, *) { return true }
        return false
        #else
        return false
        #endif
    }

    static func wantsTabletop(
        supportsNativeSplit: Bool = supportsNativeVerticalSplit,
        isRegularWidth: Bool,
        geometry: ChatTabletopGeometrySnapshot,
        hingeState: HCDuoHingeState,
        isBookPostureActive: Bool = false,
        forcedTabletopOverride: Bool = HCDuoTabletopPosturePolicy.isForcedTabletopModeEnabled()
    ) -> Bool {
        guard supportsNativeSplit else { return false }
        let s = geometry.representativeSize
        return HCDuoTabletopPosturePolicy.wantsTabletopPosture(
            isRegularWidth: isRegularWidth, width: s.width, height: s.height,
            hingeState: hingeState, isBookPostureActive: isBookPostureActive,
            forcedTabletopOverride: forcedTabletopOverride
        )
    }

    static func resolveActivePosture(
        supportsNativeSplit: Bool = supportsNativeVerticalSplit,
        isRegularWidth: Bool,
        geometry: ChatTabletopGeometrySnapshot,
        hingeState: HCDuoHingeState,
        hasActiveModal: Bool,
        currentTabletopPosture: Bool,
        isBookPostureActive: Bool = false,
        forcedTabletopOverride: Bool = HCDuoTabletopPosturePolicy.isForcedTabletopModeEnabled()
    ) -> Bool {
        guard supportsNativeSplit else { return false }
        let s = geometry.representativeSize
        return HCDuoTabletopPosturePolicy.isTabletopPosture(
            isRegularWidth: isRegularWidth, width: s.width, height: s.height,
            hingeState: hingeState, hasActiveModal: hasActiveModal,
            currentTabletopPosture: currentTabletopPosture,
            isBookPostureActive: isBookPostureActive,
            forcedTabletopOverride: forcedTabletopOverride
        )
    }
}

/// Live reference-type reconciliation probe owned by `ChatTabletopPostureObserver` serving as the
/// single production decision engine for Tabletop Posture eligibility, ancestor Book Posture mutual
/// exclusion, and modal/editing/dictation deferral (matching `HCDuoWindowModalProbeBox`).
@MainActor
final class ChatTabletopDeferralProbeBox {
    var supportsNativeSplit: Bool = ChatTabletopPostureSupport.supportsNativeVerticalSplit
    var isRegularWidth = false
    var geometry: ChatTabletopGeometrySnapshot = .unmeasured
    var hingeState: HCDuoHingeState = .unavailable
    var forcedTabletopOverride: Bool = HCDuoTabletopPosturePolicy.isForcedTabletopModeEnabled()

    var hasRowAction = false
    var isComposerModalPresented = false
    var hasSceneModal = false
    var hasSidebarModal = false
    var isVoiceDictationActive = false
    var isComposerFocused = false

    var modalPresentationOverride: (() -> Bool)?
    var textInputActiveOverride: (() -> Bool)?
    var bookPostureActiveOverride: (() -> Bool)?
    var scrollTransitionActiveProbe: (() -> Bool)?

    #if canImport(UIKit)
    weak var window: UIWindow?
    weak var anchorView: UIView?
    #endif

    var hasPresentedUIKitModal: Bool {
        if let modalPresentationOverride { return modalPresentationOverride() }
        #if canImport(UIKit)
        return window?.rootViewController?.presentedViewController != nil
        #else
        return false
        #endif
    }

    var hasActiveTextInputOrIME: Bool {
        if let textInputActiveOverride { return textInputActiveOverride() }
        #if canImport(UIKit)
        guard let window else { return false }
        return HCDuoWindowModalProbeBox.containsActiveTextInputOrIME(in: window)
        #else
        return false
        #endif
    }

    var isShellBookPostureActive: Bool {
        if let bookPostureActiveOverride { return bookPostureActiveOverride() }
        #if canImport(UIKit)
        return Self.hasActiveBookAncestor(from: anchorView, window: window)
        #else
        return false
        #endif
    }

    #if canImport(UIKit)
    static func hasActiveBookAncestor(from view: UIView?, window: UIWindow?) -> Bool {
        var responder: UIResponder? = view ?? window?.rootViewController
        while let current = responder {
            if let home = current as? HCDuoHomeController,
               home.isUsingBookArrangement || home.activeMode == .book {
                return true
            }
            #if compiler(>=6.4)
            if #available(iOS 27.1, *),
               let arrangement = current as? UIArrangementViewController,
               !(arrangement is ChatTabletopArrangementController),
               arrangement.state(for: .primary)?.splitAxis == .horizontal
                || arrangement.state(for: .secondary)?.splitAxis == .horizontal {
                return true
            }
            #endif
            responder = current.next
        }
        return false
    }
    #endif

    var wantsTabletop: Bool {
        ChatTabletopPostureSupport.wantsTabletop(
            supportsNativeSplit: supportsNativeSplit, isRegularWidth: isRegularWidth,
            geometry: geometry, hingeState: hingeState,
            isBookPostureActive: isShellBookPostureActive, forcedTabletopOverride: forcedTabletopOverride
        )
    }

    var hasPendingBookExclusionReconcile: Bool {
        isShellBookPostureActive && ChatTabletopPostureSupport.wantsTabletop(
            supportsNativeSplit: supportsNativeSplit, isRegularWidth: isRegularWidth,
            geometry: geometry, hingeState: hingeState,
            isBookPostureActive: false, forcedTabletopOverride: forcedTabletopOverride
        )
    }

    var shouldDeferPostureSwap: Bool {
        ChatTabletopModalGuard.hasActiveModal(
            hasRowAction: hasRowAction, isComposerModalPresented: isComposerModalPresented,
            hasSceneModal: hasSceneModal, hasSidebarModal: hasSidebarModal,
            hasPresentedUIKitModal: hasPresentedUIKitModal,
            isVoiceDictationActive: isVoiceDictationActive,
            isTextInputOrIMEActive: isComposerFocused || hasActiveTextInputOrIME,
            isScrollTransitionActive: scrollTransitionActiveProbe?() ?? false
        )
    }

    func resolvedNextPosture(currentTabletopPosture: Bool) -> Bool {
        if isShellBookPostureActive { return false }
        let desired = wantsTabletop
        guard desired != currentTabletopPosture else { return currentTabletopPosture }
        return ChatTabletopPostureSupport.resolveActivePosture(
            supportsNativeSplit: supportsNativeSplit, isRegularWidth: isRegularWidth,
            geometry: geometry, hingeState: hingeState, hasActiveModal: shouldDeferPostureSwap,
            currentTabletopPosture: currentTabletopPosture, isBookPostureActive: false,
            forcedTabletopOverride: forcedTabletopOverride
        )
    }
}

/// Concrete non-generic container switching between the standard chat column and the iOS 27.1+
/// Duo Tabletop vertical split while keeping `ChatFeatureView.body` stack depth shallow.
struct ChatTabletopAdaptiveSurface: View {
    let isTabletopActive: Bool
    let creaseInsets: HCDuoTabletopCreaseInsets
    let outerTopSafeAreaInset: CGFloat
    let outerBottomSafeAreaInset: CGFloat
    let store: AppStore
    let scene: SceneSession
    let primaryTopPane: () -> AnyView
    let secondaryBottomDeck: () -> AnyView
    let standardContent: () -> AnyView

    var body: some View {
        #if canImport(UIKit) && compiler(>=6.4)
        if isTabletopActive, #available(iOS 27.1, *) {
            ChatTabletopSplitHost(
                store: store,
                scene: scene,
                creaseInsets: creaseInsets,
                outerTopSafeAreaInset: outerTopSafeAreaInset,
                outerBottomSafeAreaInset: outerBottomSafeAreaInset,
                primary: primaryTopPane(),
                secondary: secondaryBottomDeck()
            )
            // Keep the horizontal crease split locked to the physical hinge midpoint even while
            // the software keyboard rises inside the lower `.secondary` pane.
            .ignoresSafeArea(.all)
        } else {
            standardContent()
        }
        #else
        standardContent()
        #endif
    }
}

/// Concrete non-generic leaf isolating Tabletop Posture geometry, Book mutual exclusion,
/// modal/IME/dictation-protected reconciliation, and `dockInsetBridge` detachment.
struct ChatTabletopPostureObserver: View {
    let scene: SceneSession
    let compactFloating: HCCompactFloatingController
    let isRegularWidth: Bool
    let hingeState: HCDuoHingeState
    let hasRowAction: Bool
    let hasSidebarModal: Bool
    let isComposerFocused: Bool
    let isKeyboardActive: Bool
    #if canImport(UIKit)
    let windowBox: ChatFeatureView.WeakWindowBox
    let dockInsetBridge: ChatFeatureView.ChatFloatingDockInsetBridge
    let onWindowBoundsChanged: (CGSize?) -> Void
    #endif
    let isScrollTransitionInFlight: () -> Bool
    let onWillCommitPostureChange: () -> Void
    @Binding var geometrySnapshot: ChatTabletopGeometrySnapshot
    @Binding var committedTabletopPosture: Bool
    @State private var deferralProbe = ChatTabletopDeferralProbeBox()
    @State private var reconcileTask: Task<Void, Never>?

    private var hasSceneModal: Bool {
        scene.showWorkspaceFilesSheet || scene.presentedWebPage != nil
            || scene.backgroundTasksSheet != nil || scene.showQuickSwitcher
            || scene.settingsSheetPresented || scene.chatInboxPresented
            || scene.contextResetTarget != nil || scene.imBindingTarget != nil
            || scene.newSessionWorkspaceJid != nil
    }

    private struct ReconcileTrigger: Equatable {
        let isRegularWidth: Bool
        let geometry: ChatTabletopGeometrySnapshot
        let hingeState: HCDuoHingeState
        let hasRowAction: Bool
        let isComposerModalPresented: Bool
        let hasSceneModal: Bool
        let hasSidebarModal: Bool
        let isVoiceDictationActive: Bool
        let isComposerFocused: Bool
        let isKeyboardActive: Bool
    }

    var body: some View {
        let trigger = ReconcileTrigger(
            isRegularWidth: isRegularWidth,
            geometry: geometrySnapshot,
            hingeState: hingeState,
            hasRowAction: hasRowAction,
            isComposerModalPresented: scene.composerModalPresented || compactFloating.isComposerModalPresented,
            hasSceneModal: hasSceneModal,
            hasSidebarModal: hasSidebarModal,
            isVoiceDictationActive: scene.voiceDictation.isBusyOrActive,
            isComposerFocused: isComposerFocused,
            isKeyboardActive: isKeyboardActive
        )
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                #if canImport(UIKit)
                let resolvedWindow = windowBox.window ?? (scene.hostWindow as? UIWindow)
                deferralProbe.window = resolvedWindow
                deferralProbe.anchorView = windowBox.anchorView
                windowBox.onWindowChanged = { [weak deferralProbe, weak windowBox] window in
                    deferralProbe?.window = window
                    deferralProbe?.anchorView = windowBox?.anchorView
                    onWindowBoundsChanged(window?.bounds.size)
                }
                windowBox.onWindowBoundsChanged = { size in onWindowBoundsChanged(size) }
                if let size = resolvedWindow?.bounds.size {
                    onWindowBoundsChanged(size)
                }
                #endif
                reconcilePosture(with: trigger)
            }
            .onChange(of: trigger, initial: true) { _, nextTrigger in
                reconcilePosture(with: nextTrigger)
            }
            .onChange(of: committedTabletopPosture, initial: true) { _, active in
                #if canImport(UIKit)
                dockInsetBridge.setDetachedForTabletop(active)
                #endif
            }
            .onDisappear {
                reconcileTask?.cancel()
                reconcileTask = nil
                #if canImport(UIKit)
                windowBox.onWindowChanged = nil
                windowBox.onWindowBoundsChanged = nil
                dockInsetBridge.setDetachedForTabletop(false)
                #endif
            }
    }

    private func reconcilePosture(with trigger: ReconcileTrigger) {
        deferralProbe.isRegularWidth = trigger.isRegularWidth
        deferralProbe.geometry = trigger.geometry
        deferralProbe.hingeState = trigger.hingeState
        deferralProbe.hasRowAction = trigger.hasRowAction
        deferralProbe.isComposerModalPresented = trigger.isComposerModalPresented
        deferralProbe.hasSceneModal = trigger.hasSceneModal
        deferralProbe.hasSidebarModal = trigger.hasSidebarModal
        deferralProbe.isVoiceDictationActive = trigger.isVoiceDictationActive
        deferralProbe.isComposerFocused = trigger.isComposerFocused
        deferralProbe.scrollTransitionActiveProbe = isScrollTransitionInFlight
        #if canImport(UIKit)
        deferralProbe.window = windowBox.window ?? (scene.hostWindow as? UIWindow)
        deferralProbe.anchorView = windowBox.anchorView
        #endif

        let next = deferralProbe.resolvedNextPosture(currentTabletopPosture: committedTabletopPosture)
        if committedTabletopPosture != next {
            onWillCommitPostureChange()
            committedTabletopPosture = next
        }
        if deferralProbe.wantsTabletop != committedTabletopPosture || deferralProbe.hasPendingBookExclusionReconcile {
            schedulePendingReconcileIfNeeded()
        } else {
            reconcileTask?.cancel()
            reconcileTask = nil
        }
    }

    private func schedulePendingReconcileIfNeeded() {
        guard reconcileTask == nil else { return }
        let probe = deferralProbe
        reconcileTask = Task { @MainActor in
            defer { reconcileTask = nil }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                let resolved = probe.resolvedNextPosture(currentTabletopPosture: committedTabletopPosture)
                if committedTabletopPosture != resolved {
                    onWillCommitPostureChange()
                    committedTabletopPosture = resolved
                }
                if probe.wantsTabletop == committedTabletopPosture && !probe.hasPendingBookExclusionReconcile {
                    return
                }
            }
        }
    }
}

/// Dedicated lower-pane input deck mounted in `.secondary` during Duo Tabletop Posture.
/// Scrollable when constrained by the software keyboard so Send controls never clip offscreen.
struct ChatTabletopDeckView: View {
    @Environment(\.hcPalette) private var palette
    let scene: SceneSession
    let scroll: ChatScrollController
    let compactFloating: HCCompactFloatingController
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    let composerHorizontalPadding: CGFloat
    let isKeyboardActive: Bool
    let isSoftwareKeyboardCoveringComposer: Bool
    let reduceMotion: Bool
    #if canImport(UIKit)
    let dockInsetBridge: ChatFeatureView.ChatFloatingDockInsetBridge
    #endif
    @Binding var isComposerFocused: Bool
    @Binding var composerHeight: CGFloat

    @ViewBuilder
    private var dockView: some View {
        #if canImport(UIKit)
        ChatBottomInsetDockView(
            scene: scene, scroll: scroll, compactFloating: compactFloating,
            showsLiveTurn: showsLiveTurn, horizontalPadding: horizontalPadding,
            composerHorizontalPadding: composerHorizontalPadding,
            isKeyboardActive: isKeyboardActive,
            isSoftwareKeyboardCoveringComposer: isSoftwareKeyboardCoveringComposer,
            isCompactFloatingCollapsed: false, centersComposer: false,
            centeredComposerLift: 0, reduceMotion: reduceMotion,
            isTabletopDeck: true, dockInsetBridge: dockInsetBridge,
            isComposerFocused: $isComposerFocused, composerHeight: $composerHeight
        )
        #else
        ChatBottomInsetDockView(
            scene: scene, scroll: scroll, compactFloating: compactFloating,
            showsLiveTurn: showsLiveTurn, horizontalPadding: horizontalPadding,
            composerHorizontalPadding: composerHorizontalPadding,
            isKeyboardActive: isKeyboardActive,
            isSoftwareKeyboardCoveringComposer: isSoftwareKeyboardCoveringComposer,
            isCompactFloatingCollapsed: false, centersComposer: false,
            centeredComposerLift: 0, reduceMotion: reduceMotion,
            isTabletopDeck: true,
            isComposerFocused: $isComposerFocused, composerHeight: $composerHeight
        )
        #endif
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            dockView
                .padding(.top, isSoftwareKeyboardCoveringComposer ? 6 : 14)
                .frame(maxWidth: .infinity, alignment: .top)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.groupedBackground.ignoresSafeArea())
        .overlay(alignment: .top) {
            Rectangle().fill(palette.border).frame(height: 0.5)
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-tabletop-input-deck")
    }
}

#if canImport(UIKit) && compiler(>=6.4)
/// Vertical Duo Tabletop Posture host backed by iOS 27.1+ `UIArrangementViewController`
/// (`UISplitArrangement().axes(.vertical)`). Forwards environment values explicitly without
/// declaring any new `@Environment(AppStore.self)` property.
@available(iOS 27.1, *)
struct ChatTabletopSplitHost: UIViewControllerRepresentable {
    let store: AppStore
    let scene: SceneSession
    var creaseInsets: HCDuoTabletopCreaseInsets = .zero
    var outerTopSafeAreaInset: CGFloat = 0
    var outerBottomSafeAreaInset: CGFloat = 0
    let primary: AnyView
    let secondary: AnyView

    @Environment(\.chatUIHost) private var chatUIHost
    @Environment(\.hcPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.hcScenePhase) private var scenePhase
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    @Environment(\.hcDuoHingeState) private var duoHingeState
    @Environment(\.hcSidebarTransientState) private var sidebarTransientState
    @Environment(\.hcSidebarModalsHoisted) private var sidebarModalsHoisted
    @Environment(\.hcIsSectionActive) private var isSectionActive
    @Environment(\.chatRowUIState) private var chatRowUIState
    @Environment(\.chatFileAttachmentCoordinator) private var fileAttachmentCoordinator
    @Environment(\.chatImagePreviewHandler) private var imagePreviewHandler
    @Environment(\.renderProbeScope) private var renderProbeScope

    private func hosted(_ content: AnyView, isPrimary: Bool) -> AnyView {
        AnyView(
            content
                .environment(scene.environment)
                .environment(store)
                .environment(scene)
                .environment(\.chatUIHost, chatUIHost)
                .environment(\.hcPalette, palette)
                .environment(\.colorScheme, colorScheme)
                .environment(\.hcScenePhase, scenePhase)
                .environment(\.hcToolbarVerticalEdge, toolbarVerticalEdge)
                .environment(\.hcDuoHingeState, duoHingeState)
                .environment(\.hcSidebarTransientState, sidebarTransientState)
                .environment(\.hcSidebarModalsHoisted, sidebarModalsHoisted)
                .environment(\.hcIsSectionActive, isSectionActive)
                .environment(\.hcChatTabletopPrimaryPane, isPrimary)
                .environment(\.chatRowUIState, chatRowUIState)
                .environment(\.chatFileAttachmentCoordinator, fileAttachmentCoordinator)
                .environment(\.chatImagePreviewHandler, imagePreviewHandler)
                .environment(\.renderProbeScope, renderProbeScope)
                .tint(palette.accent)
        )
    }

    private func applyConfiguration(to controller: ChatTabletopArrangementController) {
        controller.applyInsets(
            crease: creaseInsets,
            outerTopSafeArea: outerTopSafeAreaInset,
            outerBottomSafeArea: outerBottomSafeAreaInset
        )
        controller.applyPaletteBackgrounds(
            canvas: UIColor(palette.canvas),
            deck: UIColor(palette.groupedBackground)
        )
    }

    func makeUIViewController(context: Context) -> ChatTabletopArrangementController {
        let controller = ChatTabletopArrangementController(
            primary: hosted(primary, isPrimary: true),
            secondary: hosted(secondary, isPrimary: false)
        )
        applyConfiguration(to: controller)
        return controller
    }

    func updateUIViewController(_ controller: ChatTabletopArrangementController, context: Context) {
        controller.updateContent(
            primary: hosted(primary, isPrimary: true),
            secondary: hosted(secondary, isPrimary: false)
        )
        applyConfiguration(to: controller)
    }
}

@available(iOS 27.1, *)
@MainActor
final class ChatTabletopArrangementController: UIArrangementViewController {
    let primaryHost: UIHostingController<AnyView>
    let secondaryHost: UIHostingController<AnyView>
    private var lastPrimaryFrame: CGRect?
    private var lastSecondaryFrame: CGRect?
    private var pendingCreaseInsets: HCDuoTabletopCreaseInsets = .zero
    private var pendingOuterTopSafeArea: CGFloat = 0
    private var pendingOuterBottomSafeArea: CGFloat = 0

    init(primary: AnyView, secondary: AnyView) {
        self.primaryHost = UIHostingController(rootView: primary)
        self.secondaryHost = UIHostingController(rootView: secondary)
        super.init()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        primaryHost.view.clipsToBounds = true
        secondaryHost.view.clipsToBounds = true
        // Top reading pane stays 100% immune to software keyboard safe-area changes.
        primaryHost.safeAreaRegions = [.container]
        secondaryHost.safeAreaRegions = .all

        updateArrangement(UISplitArrangement().axes(.vertical))
        setViewController(primaryHost, for: .primary)
        setViewController(secondaryHost, for: .secondary)
        reapplyPendingInsets()
    }

    func updateContent(primary: AnyView, secondary: AnyView) {
        primaryHost.rootView = primary
        secondaryHost.rootView = secondary
    }

    func applyInsets(
        crease: HCDuoTabletopCreaseInsets,
        outerTopSafeArea: CGFloat,
        outerBottomSafeArea: CGFloat
    ) {
        pendingCreaseInsets = crease
        pendingOuterTopSafeArea = outerTopSafeArea
        pendingOuterBottomSafeArea = outerBottomSafeArea

        let parentSafeTop = viewIfLoaded?.safeAreaInsets.top ?? 0
        let parentSafeBottom = viewIfLoaded?.safeAreaInsets.bottom ?? 0
        let compensatedTop = ChatTabletopSafeAreaCompensation.resolvedAdditionalInset(
            outerExpected: outerTopSafeArea, uiKitActual: parentSafeTop
        )
        let compensatedBottom = ChatTabletopSafeAreaCompensation.resolvedAdditionalInset(
            outerExpected: outerBottomSafeArea, uiKitActual: parentSafeBottom
        )
        let primaryInsets = UIEdgeInsets(top: compensatedTop, left: 0, bottom: crease.primaryBottom, right: 0)
        let secondaryInsets = UIEdgeInsets(top: crease.secondaryTop, left: 0, bottom: compensatedBottom, right: 0)
        if primaryHost.additionalSafeAreaInsets != primaryInsets {
            primaryHost.additionalSafeAreaInsets = primaryInsets
        }
        if secondaryHost.additionalSafeAreaInsets != secondaryInsets {
            secondaryHost.additionalSafeAreaInsets = secondaryInsets
        }
    }

    func applyPaletteBackgrounds(canvas: UIColor, deck: UIColor) {
        view.backgroundColor = canvas
        primaryHost.view.backgroundColor = canvas
        secondaryHost.view.backgroundColor = deck
    }

    private func reapplyPendingInsets() {
        applyInsets(
            crease: pendingCreaseInsets,
            outerTopSafeArea: pendingOuterTopSafeArea,
            outerBottomSafeArea: pendingOuterBottomSafeArea
        )
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        reapplyPendingInsets()
    }

    override func viewDidLayoutSubviews() {
        reapplyPendingInsets()
        let previousFrames = capturedPreviousFrames()
        super.viewDidLayoutSubviews()
        if !previousFrames.isEmpty {
            HCDuoBookGlideAnimator.glide(previousFrames, in: view)
        }
        recordCurrentFrames()
    }

    private func capturedPreviousFrames() -> [(UIView, CGRect)] {
        guard view.window != nil, !UIAccessibility.isReduceMotionEnabled else { return [] }
        var frames: [(UIView, CGRect)] = []
        if let f = lastPrimaryFrame, primaryHost.view.window != nil, !primaryHost.view.isHidden {
            frames.append((primaryHost.view, f))
        }
        if let f = lastSecondaryFrame, secondaryHost.view.window != nil, !secondaryHost.view.isHidden {
            frames.append((secondaryHost.view, f))
        }
        return frames
    }

    private func recordCurrentFrames() {
        guard view.window != nil else { return }
        if primaryHost.view.window != nil {
            let f = primaryHost.view.convert(primaryHost.view.bounds, to: view)
            if f.width > 0, f.height > 0 { lastPrimaryFrame = f }
        }
        if secondaryHost.view.window != nil {
            let f = secondaryHost.view.convert(secondaryHost.view.bounds, to: view)
            if f.width > 0, f.height > 0 { lastSecondaryFrame = f }
        }
    }
}
#endif
