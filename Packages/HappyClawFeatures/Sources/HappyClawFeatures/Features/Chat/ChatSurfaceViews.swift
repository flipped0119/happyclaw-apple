import SwiftUI
import HappyClawChatUI
#if canImport(UIKit)
import UIKit
#endif
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawFeatureSupport

/// Pure layout policy for the bottom accessory row directly above `GlassChatComposer` (FLP-533)
/// and the single-row compact collapsed floating bar (FLP-562):
/// - Expanded composer / Tabletop mode: anchors `BackgroundWorkDockView` at the bottom-right corner
///   aligned with the composer's trailing edge, pairing beside the circular `↓` jump button.
/// - Compact collapsed floating bubble mode (when no blocking approval banner is active): moves
///   `BackgroundWorkDockView` into the leading side of the single 44pt bottom row beside
///   `ChatCompactBottomCluster`, reclaiming ~40pt of vertical reading height on compact displays.
enum HCChatBottomAccessoryLayoutPolicy {
    enum BackgroundDockPlacement: Equatable, Sendable {
        case upperTrailingRow
        case inlineLeadingWithCompactCluster
    }

    static let backgroundDockAlignment: HorizontalAlignment = .trailing
    static let usesLeadingSpacer = true
    static let placesJumpButtonTrailingOfBackgroundDock = true
    static let compactCollapsedTopPadding: CGFloat = 4
    static let compactCollapsedMinSpacerWidth: CGFloat = 8

    static func backgroundDockPlacement(
        isTabletopDeck: Bool,
        isCompactFloatingCollapsed: Bool,
        hasBlockingApprovalBanner: Bool = false
    ) -> BackgroundDockPlacement {
        guard !isTabletopDeck, isCompactFloatingCollapsed, !hasBlockingApprovalBanner else {
            return .upperTrailingRow
        }
        return .inlineLeadingWithCompactCluster
    }

    static func compactCollapsedRowHeight(bottomPadding: CGFloat) -> CGFloat {
        let clampedBottom = bottomPadding.isFinite ? max(0, bottomPadding) : 0
        return compactCollapsedTopPadding + HCComposerHitTarget.minimum + clampedBottom
    }
}

/// Non-`@Observable` live placement gate so an outgoing `BackgroundWorkDockView`'s delayed
/// `.onDisappear` (`onVisibilityChange(false)`) during an animated collapsed ⇄ expanded transition
/// can never overwrite the replacement dock's live `hasBackgroundWorkCapsule` state (FLP-562).
@MainActor
final class HCBackgroundWorkDockVisibilityGate {
    private(set) var activePlacement: HCChatBottomAccessoryLayoutPolicy.BackgroundDockPlacement

    init(activePlacement: HCChatBottomAccessoryLayoutPolicy.BackgroundDockPlacement = .upperTrailingRow) {
        self.activePlacement = activePlacement
    }

    func setActivePlacement(_ placement: HCChatBottomAccessoryLayoutPolicy.BackgroundDockPlacement) {
        activePlacement = placement
    }

    func resolvedVisibility(
        _ incomingVisible: Bool,
        from sourcePlacement: HCChatBottomAccessoryLayoutPolicy.BackgroundDockPlacement,
        current: Bool
    ) -> Bool {
        guard sourcePlacement == activePlacement else { return current }
        return incomingVisible
    }
}

/// Quantized horizontal safe-area snapshot (rounded to whole points so scroll/typing frames never
/// invalidate `ChatFeatureView.body`).
struct ChatHorizontalSafeAreaMetrics: Equatable, Sendable {
    let safeWidth: Int
    let leading: Int
    let trailing: Int

    static let zero = ChatHorizontalSafeAreaMetrics(safeWidth: 0, leading: 0, trailing: 0)

    init(safeWidth: Int, leading: Int, trailing: Int) {
        self.safeWidth = safeWidth
        self.leading = leading
        self.trailing = trailing
    }

    init(fullWidth: CGFloat, leadingSafeArea: CGFloat, trailingSafeArea: CGFloat) {
        let clampedLeading = leadingSafeArea.isFinite ? max(0, leadingSafeArea) : 0
        let clampedTrailing = trailingSafeArea.isFinite ? max(0, trailingSafeArea) : 0
        let clampedFull = fullWidth.isFinite ? max(0, fullWidth) : 0
        self.leading = Int(clampedLeading.rounded())
        self.trailing = Int(clampedTrailing.rounded())
        self.safeWidth = max(0, Int((clampedFull - clampedLeading - clampedTrailing).rounded()))
    }
    init(safeFrame: CGRect, fullFrame: CGRect) {
        guard safeFrame.width.isFinite, safeFrame.width > 0,
              fullFrame.width.isFinite, fullFrame.width >= safeFrame.width else {
            self = .zero
            return
        }
        let leadingDelta = max(0, safeFrame.minX - fullFrame.minX)
        let trailingDelta = max(0, fullFrame.maxX - safeFrame.maxX)
        self.safeWidth = Int(safeFrame.width.rounded())
        self.leading = Int(leadingDelta.rounded())
        self.trailing = Int(trailingDelta.rounded())
    }
}

/// Zero-size `.background` leaf comparing the safe container frame against the horizontally
/// full-bleed frame in a local named coordinate space to measure asymmetric leading/trailing
/// safe areas (e.g. Duo unfolded landscape's 0pt leading vs 84pt trailing vertical toolbar)
/// without adding stack depth to `ChatFeatureView.body` or reading `.global` window coordinates.
struct ChatHorizontalSafeAreaObserver: View {
    private static let measureSpace = "chat-horizontal-safe-area-space"
    @Binding var metrics: ChatHorizontalSafeAreaMetrics
    @State private var safeFrame: CGRect = .zero
    @State private var fullFrame: CGRect = .zero

    private func sync() {
        let next = ChatHorizontalSafeAreaMetrics(safeFrame: safeFrame, fullFrame: fullFrame)
        guard next.safeWidth > 0 else { return }
        if metrics != next {
            metrics = next
        }
    }

    var body: some View {
        Color.clear
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.measureSpace)) } action: { rect in
                safeFrame = rect
                sync()
            }
            .background {
                Color.clear
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.measureSpace)) } action: { rect in
                        fullFrame = rect
                        sync()
                    }
                    .ignoresSafeArea(.container, edges: .horizontal)
            }
            .coordinateSpace(.named(Self.measureSpace))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Lightweight floating scroll overlay wrapper (FLP-498: opaque `HCFooterFog` removed so scrolled
/// messages flow cleanly beneath translucent Liquid Glass controls).
struct ChatScrollBottomOverlays: View {
    let scroll: ChatScrollController
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    var leadingPadding: CGFloat? = nil
    var trailingPadding: CGFloat? = nil
    var hideJumpButton: Bool = false

    var body: some View {
        ChatScrollOverlay(
            scroll: scroll,
            showsLiveTurn: showsLiveTurn,
            horizontalPadding: horizontalPadding,
            leadingPadding: leadingPadding,
            trailingPadding: trailingPadding,
            hideJumpButton: hideJumpButton
        )
    }
}

#if canImport(UIKit)
/// Concrete non-generic wrapper for the compact floating top bar so `ChatFeatureView.body`
/// does not inline the top chrome type tree inside `.hcSafeAreaBar(edge: .top)`.
struct ChatTopFloatingChromeBar: View {
    let isVisible: Bool
    let onToggleSearch: () -> Void
    let onToggleInspector: () -> Void
    let onOpenInspectorFromMenu: () -> Void

    var body: some View {
        if isVisible {
            HStack(spacing: 0) {
                ChatCompactTopCapsule(
                    onToggleSearch: onToggleSearch,
                    onToggleInspector: onToggleInspector,
                    onOpenInspectorFromMenu: onOpenInspectorFromMenu
                )
                Spacer(minLength: 0)
            }
            .padding(.leading, 12)
            .padding(.top, 4)
            .padding(.bottom, 4)
            .transition(.opacity)
        }
    }
}

/// Isolated leaf so scrolling updates to `scroll.showsJumpToBottom` / `scroll.isNearBottom`
/// never invalidate `ChatBottomInsetDockView` or `GlassChatComposer`.
private struct ChatBottomInlineJumpSlot: View {
    let scroll: ChatScrollController
    let showsLiveTurn: Bool
    let hideJumpButton: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let showsJump = ChatFloatingScrollAccessoryPolicy.showsJumpToBottomButton(
            showsJumpToBottom: scroll.showsJumpToBottom,
            showsLiveTurn: showsLiveTurn,
            isNearBottom: scroll.isNearBottom,
            hideJumpButton: hideJumpButton
        )
        Group {
            if showsJump {
                ChatJumpToBottomButton(scroll: scroll, showsLiveTurn: showsLiveTurn)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: showsJump)
    }
}

/// Floating `↓` jump row mounted above the steady dock ONLY when `BackgroundWorkDockView` is hidden,
/// keeping its height outside the dock's `contentInset.bottom` measurement so scrolling back to bottom
/// never shifts `maxOffsetY`.
private struct ChatBottomFloatingJumpRow: View {
    let scroll: ChatScrollController
    let showsLiveTurn: Bool
    let leadingPadding: CGFloat
    let trailingPadding: CGFloat
    let hideJumpButton: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let showsJump = ChatFloatingScrollAccessoryPolicy.showsJumpToBottomButton(
            showsJumpToBottom: scroll.showsJumpToBottom,
            showsLiveTurn: showsLiveTurn,
            isNearBottom: scroll.isNearBottom,
            hideJumpButton: hideJumpButton
        )
        HStack(alignment: .center, spacing: 8) {
            Spacer(minLength: 4)
            if showsJump {
                ChatJumpToBottomButton(scroll: scroll, showsLiveTurn: showsLiveTurn)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .frame(maxWidth: HCReadingColumnPolicy.composerMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
        .padding(.leading, leadingPadding)
        .padding(.trailing, trailingPadding)
        .padding(.bottom, showsJump ? 8 : 0)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(showsJump)
        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: showsJump)
    }
}
#endif

/// Concrete non-generic wrapper for the bottom dock (`BackgroundWorkDockView`, approval banner,
/// compact floating cluster / `GlassChatComposer`), preventing `ChatFeatureView.body` from
/// absorbing the entire composer modifier chain into its Debug stack frame.
struct ChatBottomInsetDockView: View {
    let scene: SceneSession
    let scroll: ChatScrollController
    let compactFloating: HCCompactFloatingController
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    let composerHorizontalPadding: CGFloat
    var composerPaddingInsets: EdgeInsets? = nil
    let isKeyboardActive: Bool
    let isSoftwareKeyboardCoveringComposer: Bool
    let isCompactFloatingCollapsed: Bool
    let centersComposer: Bool
    let centeredComposerLift: CGFloat
    let reduceMotion: Bool
    var isTabletopDeck: Bool = false
    #if canImport(UIKit)
    let dockInsetBridge: ChatFeatureView.ChatFloatingDockInsetBridge
    #endif
    @Binding var isComposerFocused: Bool
    @Binding var composerHeight: CGFloat
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    @State private var hasBackgroundWorkCapsule = false
    @State private var backgroundWorkVisibilityGate = HCBackgroundWorkDockVisibilityGate()
    #if canImport(UIKit)
    @State private var bottomSafeAreaInset: CGFloat = 0
    @State private var bottomSafeAreaTracker = BottomSafeAreaTracker()

    @MainActor
    private final class BottomSafeAreaTracker {
        var dockMaxY: CGFloat?
        var extendedBottomMaxY: CGFloat?

        func resolvedInset() -> CGFloat? {
            guard let dockMaxY, let extendedBottomMaxY else { return nil }
            return HCComposerMetrics.resolvedBottomSafeAreaInset(
                dockMaxY: dockMaxY,
                extendedBottomMaxY: extendedBottomMaxY
            )
        }
    }

    private struct DockGeometry: Equatable {
        let minY: CGFloat
        let maxY: CGFloat
    }

    private func syncMeasuredBottomSafeArea() {
        guard let measured = bottomSafeAreaTracker.resolvedInset() else { return }
        if abs(bottomSafeAreaInset - measured) > 0.5 {
            bottomSafeAreaInset = measured
        }
    }
    #endif

    private var resolvedComposerLeadingPadding: CGFloat {
        composerPaddingInsets?.leading ?? composerHorizontalPadding
    }

    private var resolvedComposerTrailingPadding: CGFloat {
        composerPaddingInsets?.trailing ?? composerHorizontalPadding
    }

    var body: some View {
        VStack(spacing: 0) {
            #if canImport(UIKit)
            if !isTabletopDeck && !isCompactFloatingCollapsed && !hasBackgroundWorkCapsule {
                ChatBottomFloatingJumpRow(
                    scroll: scroll,
                    showsLiveTurn: showsLiveTurn,
                    leadingPadding: resolvedComposerLeadingPadding,
                    trailingPadding: resolvedComposerTrailingPadding,
                    hideJumpButton: false
                )
            }
            #endif

            steadyDockContent
                #if canImport(UIKit)
                .onGeometryChange(for: DockGeometry.self) { proxy in
                    guard !isTabletopDeck else { return DockGeometry(minY: 0, maxY: 0) }
                    let frame = proxy.frame(in: .named(ChatFeatureView.surfaceChromeSpace))
                    return DockGeometry(minY: frame.minY, maxY: frame.maxY)
                } action: { geo in
                    guard !isTabletopDeck else { return }
                    dockInsetBridge.updateDockMinY(geo.minY)
                    bottomSafeAreaTracker.dockMaxY = geo.maxY
                    syncMeasuredBottomSafeArea()
                }
                #endif
        }
    }

    private var steadyDockContent: some View {
        @Bindable var bindableCompactFloating = compactFloating
        let backgroundDockPlacement = HCChatBottomAccessoryLayoutPolicy.backgroundDockPlacement(
            isTabletopDeck: isTabletopDeck,
            isCompactFloatingCollapsed: isCompactFloatingCollapsed,
            hasBlockingApprovalBanner: compactFloating.hasBlockingFooter
        )
        backgroundWorkVisibilityGate.setActivePlacement(backgroundDockPlacement)
        return VStack(spacing: 0) {
            if backgroundDockPlacement == .upperTrailingRow {
                // Unified slim (~28–30pt) background work capsule anchored at the bottom-right above
                // the composer's trailing edge, pairing beside the circular `↓` jump button (FLP-533).
                HStack(alignment: .center, spacing: 8) {
                    Spacer(minLength: 4)
                    BackgroundWorkDockView(
                        isKeyboardActive: isKeyboardActive,
                        bottomSpacing: 0,
                        onVisibilityChange: { visible in
                            let resolved = backgroundWorkVisibilityGate.resolvedVisibility(
                                visible,
                                from: .upperTrailingRow,
                                current: hasBackgroundWorkCapsule
                            )
                            if hasBackgroundWorkCapsule != resolved {
                                hasBackgroundWorkCapsule = resolved
                            }
                        }
                    )
                    #if canImport(UIKit)
                    if !isTabletopDeck && hasBackgroundWorkCapsule {
                        ChatBottomInlineJumpSlot(
                            scroll: scroll,
                            showsLiveTurn: showsLiveTurn,
                            hideJumpButton: isCompactFloatingCollapsed
                        )
                    }
                    #endif
                }
                .frame(maxWidth: HCReadingColumnPolicy.composerMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
                .padding(.leading, resolvedComposerLeadingPadding)
                .padding(.trailing, resolvedComposerTrailingPadding)
                .padding(.bottom, hasBackgroundWorkCapsule ? (isTabletopDeck ? 8 : 6) : 0)
                .frame(maxWidth: .infinity)
            }

            // Leaf view reading `workItemsStore` directly so `ChatFeatureView.body` stays
            // unsubscribed from full `workItems` updates while keeping approvals pinned above composer.
            WorkItemApprovalComposerBanner(
                horizontalPadding: composerHorizontalPadding,
                leadingPadding: resolvedComposerLeadingPadding,
                trailingPadding: resolvedComposerTrailingPadding
            )

            if !isTabletopDeck && isCompactFloatingCollapsed {
                #if canImport(UIKit)
                let collapsedBottomPadding = HCComposerMetrics.dockBottomPadding(
                    isMac: false,
                    isSoftwareKeyboardVisible: false,
                    bottomSafeAreaInset: bottomSafeAreaInset
                )
                HStack(alignment: .center, spacing: 0) {
                    if backgroundDockPlacement == .inlineLeadingWithCompactCluster {
                        BackgroundWorkDockView(
                            isKeyboardActive: isKeyboardActive,
                            bottomSpacing: 0,
                            horizontalAlignment: .leading,
                            onVisibilityChange: { visible in
                                let resolved = backgroundWorkVisibilityGate.resolvedVisibility(
                                    visible,
                                    from: .inlineLeadingWithCompactCluster,
                                    current: hasBackgroundWorkCapsule
                                )
                                if hasBackgroundWorkCapsule != resolved {
                                    hasBackgroundWorkCapsule = resolved
                                }
                            }
                        )
                        .layoutPriority(0)
                    }
                    Spacer(minLength: HCChatBottomAccessoryLayoutPolicy.compactCollapsedMinSpacerWidth)
                    ChatCompactBottomCluster(
                        scroll: scroll,
                        onStop: { Task { await scene.stopActiveSession() } },
                        onAttachAction: { action in
                            withAnimation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion)) {
                                compactFloating.expandAndAttach(action)
                            }
                        },
                        onExpand: {
                            withAnimation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion)) {
                                compactFloating.expandAndFocus()
                            }
                            isComposerFocused = true
                        }
                    )
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }
                .padding(.leading, 14)
                .padding(.trailing, HCDuoOuterLayoutPolicy.compactBottomClusterTrailingPadding(verticalToolbarEdge: toolbarVerticalEdge))
                .padding(.top, HCChatBottomAccessoryLayoutPolicy.compactCollapsedTopPadding)
                .padding(.bottom, collapsedBottomPadding)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
                #else
                Color.clear
                    .frame(height: 60)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                #endif
            } else {
                #if canImport(UIKit)
                let composerBottomPadding: CGFloat = isTabletopDeck
                    ? (isSoftwareKeyboardCoveringComposer ? 6 : 8)
                    : HCComposerMetrics.dockBottomPadding(
                        isMac: false,
                        isSoftwareKeyboardVisible: isSoftwareKeyboardCoveringComposer,
                        bottomSafeAreaInset: bottomSafeAreaInset
                    )
                #else
                let composerBottomPadding = HCComposerMetrics.dockBottomPadding(
                    isMac: true,
                    isSoftwareKeyboardVisible: isSoftwareKeyboardCoveringComposer,
                    bottomSafeAreaInset: 0
                )
                #endif
                VStack(spacing: 0) {
                    GlassChatComposer(
                        isComposerFocused: $isComposerFocused,
                        isKeyboardActive: isKeyboardActive,
                        isSoftwareKeyboardVisible: isSoftwareKeyboardCoveringComposer,
                        isTabletopDeck: isTabletopDeck,
                        pendingCompactAttachAction: $bindableCompactFloating.pendingAttachAction,
                        isComposerModalPresented: $bindableCompactFloating.isComposerModalPresented
                    )
                    .frame(maxWidth: HCReadingColumnPolicy.composerMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
                    .padding(.leading, resolvedComposerLeadingPadding)
                    .padding(.trailing, resolvedComposerTrailingPadding)
                    .padding(.top, 0)
                    .padding(.bottom, composerBottomPadding)
                    // Only the macOS centred composer reads these heights; on iOS they changed every
                    // keyboard frame and re-rendered the page for nothing, so iOS reports a constant.
                    .onGeometryChange(for: CGFloat.self) { ChatFeatureView.macOnlyHeight($0) } action: { composerHeight = $0 }
                    .padding(.bottom, isTabletopDeck ? 0 : centeredComposerLift)
                    .frame(maxWidth: .infinity)
                    .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: centersComposer)
                    .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: scene.activeFollowUps.count)
                }
            }
        }
        .background {
            if !isTabletopDeck {
                #if canImport(UIKit)
                ChatComposerDockBacking(
                    isSoftwareKeyboardVisible: !isCompactFloatingCollapsed && isSoftwareKeyboardCoveringComposer,
                    allowsOpaqueBacking: !isCompactFloatingCollapsed,
                    onExtendedBottomMaxYChange: { extendedMaxY in
                        bottomSafeAreaTracker.extendedBottomMaxY = extendedMaxY
                        syncMeasuredBottomSafeArea()
                    }
                )
                #else
                if !isCompactFloatingCollapsed {
                    ChatComposerDockBacking(isSoftwareKeyboardVisible: isSoftwareKeyboardCoveringComposer)
                }
                #endif
            }
        }
    }
}

private struct ChatComposerDockBacking: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let isSoftwareKeyboardVisible: Bool
    var allowsOpaqueBacking: Bool = true
    #if canImport(UIKit)
    let onExtendedBottomMaxYChange: (CGFloat) -> Void
    #endif

    var body: some View {
        let opaque = allowsOpaqueBacking && (isSoftwareKeyboardVisible || reduceTransparency || palette.reduceGlassEffects)
        palette.canvas
            .opacity(opaque ? 1 : 0)
            #if canImport(UIKit)
            // Measure INSIDE `.ignoresSafeArea(.container, edges: .bottom)` so the expanded bottom
            // edge captures the real Home Indicator height even when the parent overlay sits inside
            // the safe area (FLP-506).
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .named(ChatFeatureView.surfaceChromeSpace)).maxY
            } action: { maxY in
                onExtendedBottomMaxYChange(maxY)
            }
            .ignoresSafeArea(.container, edges: .bottom)
            #else
            .ignoresSafeArea(edges: .bottom)
            #endif
            .allowsHitTesting(false)
    }
}

#if canImport(UIKit)
/// Concrete non-generic wrapper for the iOS `UICollectionView` chat surface so its modifier chain
/// lives in its own shallow stack frame instead of inside `ChatFeatureView.body`.
struct ChatCollectionSurfaceView: View {
    let model: ChatCollectionListModel
    let adapter: CollectionChatViewportAdapter
    let callbacks: ChatCollectionCallbacks
    let scroll: ChatScrollController
    let rowUIState: ChatRowUIStateStore
    let rowPin: ChatRowPin
    @Binding var rowAction: ChatRowAction?
    @Binding var collectionTopSafeAreaInset: CGFloat
    let dockInsetBridge: ChatFeatureView.ChatFloatingDockInsetBridge
    let isContentUnderTopBar: Bool
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    let hideJumpButton: Bool
    let onAppear: () -> Void
    @Environment(\.hcChatTabletopPrimaryPane) private var isTabletopPrimaryPane

    var body: some View {
        ChatCollectionList(
            model: model,
            adapter: adapter,
            callbacks: callbacks
        )
        // Measure the full-bleed expanded list bottom edge INSIDE `.ignoresSafeArea` so
        // `dockInsetBridge` computes the exact overlap to sync into `contentInset.bottom`.
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.frame(in: .named(ChatFeatureView.surfaceChromeSpace)).maxY
        } action: { maxY in
            dockInsetBridge.updateListMaxY(maxY)
        }
        // Full-bleed under top navigation bar and (outside Tabletop primary pane) bottom Home Indicator.
        // In Tabletop `.primary`, preserve bottom safe area so messages clear the horizontal hinge crease.
        .ignoresSafeArea(.container, edges: isTabletopPrimaryPane ? .top : [.top, .bottom])
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.safeAreaInsets.top
        } action: { topInset in
            if abs(collectionTopSafeAreaInset - topInset) > 0.5 {
                collectionTopSafeAreaInset = topInset
            }
        }
        .hcSoftScrollEdge()
        .hcTopScrollEdgeBlur(isContentUnderBar: isContentUnderTopBar)
        // Row expand/collapse flags and row sheets live at list scope so a recycled row
        // comes back with its state on its first frame.
        .environment(\.chatRowUIState, rowUIState)
        .modifier(ChatRowActionPresenter(action: $rowAction))
        .environment(\.chatRowPin, rowPin)
        .onAppear(perform: onAppear)
    }
}
#endif

/// Concrete non-generic wrapper for the SwiftUI `LazyVStack` chat surface so iOS `UICollectionView`
/// builds never pay Debug stack space for the SwiftUI scroll surface's generic type tree.
struct ChatSwiftUISurfaceView: View {
    let viewport: SwiftUIChatViewportAdapter
    let scroll: ChatScrollController
    let rowUIState: ChatRowUIStateStore
    let rowPin: ChatRowPin
    @Binding var rowAction: ChatRowAction?
    let isContentUnderTopBar: Bool
    let followsBottomOnSizeChange: Bool
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    let hideJumpButton: Bool
    #if canImport(UIKit)
    private struct SwiftUIBottomGeometry: Equatable {
        let maxY: CGFloat
        let safeAreaBottom: CGFloat
    }

    let dockInsetBridge: ChatFeatureView.ChatFloatingDockInsetBridge
    @State private var bottomDockOverlap: CGFloat = 0
    @State private var bottomSafeAreaInset: CGFloat = 0
    @Environment(\.hcChatTabletopPrimaryPane) private var isTabletopPrimaryPane
    #endif
    let content: () -> AnyView
    let onScrollSample: (ScrollSample, ScrollSample) -> Void
    let onAppearWithProxy: (ScrollViewProxy) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                content()
            }
            #if canImport(UIKit)
            .contentMargins(
                .bottom,
                ChatCollectionBottomInset.resolvedContentInsetBottom(
                    dockOverlap: bottomDockOverlap,
                    uiKitSafeAreaBottom: bottomSafeAreaInset
                ),
                for: .scrollContent
            )
            .onGeometryChange(for: SwiftUIBottomGeometry.self) { geo in
                SwiftUIBottomGeometry(
                    maxY: geo.frame(in: .named(ChatFeatureView.surfaceChromeSpace)).maxY,
                    safeAreaBottom: geo.safeAreaInsets.bottom
                )
            } action: { geo in
                dockInsetBridge.updateListMaxY(geo.maxY)
                if abs(bottomSafeAreaInset - geo.safeAreaBottom) > 0.5 {
                    bottomSafeAreaInset = geo.safeAreaBottom
                }
            }
            .ignoresSafeArea(.container, edges: isTabletopPrimaryPane ? [] : .bottom)
            #endif
            .hcSoftScrollEdge()
            .hcTopScrollEdgeBlur(isContentUnderBar: isContentUnderTopBar)
            .accessibilityIdentifier("chat-message-scroll")
            // Row expand/collapse flags and row sheets live at list scope so a recycled row
            // comes back with its state on its first frame (no height jump on re-entry).
            .environment(\.chatRowUIState, rowUIState)
            .modifier(ChatRowActionPresenter(action: $rowAction))
            .defaultScrollAnchor(.top, for: .alignment)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(followsBottomOnSizeChange ? .bottom : nil, for: .sizeChanges)
            .environment(\.chatRowPin, rowPin)
            .scrollDismissesKeyboard(.interactively)
            .onScrollPhaseChange { oldPhase, newPhase in
                scroll.handle(.scrollPhaseChanged(old: .init(oldPhase), new: .init(newPhase)))
            }
            .onScrollGeometryChange(for: ScrollSample.self) { geo in
                ScrollSample(
                    isContentUnderTopBar: geo.contentOffset.y + geo.contentInsets.top > 1,
                    band: ChatVisibleBand(geo),
                    bucket: geo.containerSize.height > 0 ? HCChatScrollPolicy.bottomBucket(
                        contentOffsetY: geo.contentOffset.y,
                        contentHeight: geo.contentSize.height,
                        containerHeight: geo.containerSize.height,
                        topInset: geo.contentInsets.top
                    ) : nil
                )
            } action: { old, new in
                onScrollSample(old, new)
            }
            #if !canImport(UIKit)
            .overlay(alignment: .bottom) {
                ChatScrollBottomOverlays(
                    scroll: scroll,
                    showsLiveTurn: showsLiveTurn,
                    horizontalPadding: horizontalPadding,
                    hideJumpButton: hideJumpButton
                )
            }
            #endif
            .onAppear {
                #if canImport(UIKit)
                bottomDockOverlap = dockInsetBridge.currentOverlap
                dockInsetBridge.onOverlapChangedForSwiftUI = { overlap in
                    if abs(bottomDockOverlap - overlap) > 0.5 {
                        bottomDockOverlap = overlap
                    }
                }
                #endif
                onAppearWithProxy(proxy)
            }
            #if canImport(UIKit)
            .onDisappear {
                dockInsetBridge.onOverlapChangedForSwiftUI = nil
            }
            #endif
        }
    }
}
