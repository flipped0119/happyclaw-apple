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

/// Lightweight floating scroll overlay wrapper (FLP-498: opaque `HCFooterFog` removed so scrolled
/// messages flow cleanly beneath translucent Liquid Glass controls).
struct ChatScrollBottomOverlays: View {
    let scroll: ChatScrollController
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    var hideJumpButton: Bool = false

    var body: some View {
        ChatScrollOverlay(
            scroll: scroll,
            showsLiveTurn: showsLiveTurn,
            horizontalPadding: horizontalPadding,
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
    let horizontalPadding: CGFloat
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
        .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
        .padding(.horizontal, horizontalPadding)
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
    @State private var hasBackgroundWorkCapsule = false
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

    var body: some View {
        VStack(spacing: 0) {
            #if canImport(UIKit)
            if !isTabletopDeck && !hasBackgroundWorkCapsule {
                ChatBottomFloatingJumpRow(
                    scroll: scroll,
                    showsLiveTurn: showsLiveTurn,
                    horizontalPadding: horizontalPadding,
                    hideJumpButton: isCompactFloatingCollapsed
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
        return VStack(spacing: 0) {
            // Unified slim (~28–30pt) background work capsule shared on the exact same horizontal
            // row with the circular `↓` jump-to-bottom button so neither stacks into two tiers.
            HStack(alignment: .center, spacing: 8) {
                BackgroundWorkDockView(
                    isKeyboardActive: isKeyboardActive,
                    bottomSpacing: 0,
                    onVisibilityChange: { visible in
                        if hasBackgroundWorkCapsule != visible {
                            hasBackgroundWorkCapsule = visible
                        }
                    }
                )
                #if canImport(UIKit)
                if !isTabletopDeck && hasBackgroundWorkCapsule {
                    Spacer(minLength: 4)
                    ChatBottomInlineJumpSlot(
                        scroll: scroll,
                        showsLiveTurn: showsLiveTurn,
                        hideJumpButton: isCompactFloatingCollapsed
                    )
                }
                #endif
            }
            .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
            .padding(.horizontal, horizontalPadding)
            .padding(.bottom, hasBackgroundWorkCapsule ? (isTabletopDeck ? 8 : 6) : 0)
            .frame(maxWidth: .infinity)

            // Leaf view reading `workItemsStore` directly so `ChatFeatureView.body` stays
            // unsubscribed from full `workItems` updates while keeping approvals pinned above composer.
            WorkItemApprovalComposerBanner(horizontalPadding: composerHorizontalPadding)

            if !isTabletopDeck && isCompactFloatingCollapsed {
                #if canImport(UIKit)
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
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
                }
                .padding(.trailing, 14)
                .padding(.top, 4)
                .padding(.bottom, 8)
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
                    .padding(.horizontal, composerHorizontalPadding)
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
                .background {
                    if !isTabletopDeck {
                        #if canImport(UIKit)
                        ChatComposerDockBacking(
                            isSoftwareKeyboardVisible: isSoftwareKeyboardCoveringComposer,
                            onExtendedBottomMaxYChange: { extendedMaxY in
                                bottomSafeAreaTracker.extendedBottomMaxY = extendedMaxY
                                syncMeasuredBottomSafeArea()
                            }
                        )
                        #else
                        ChatComposerDockBacking(isSoftwareKeyboardVisible: isSoftwareKeyboardCoveringComposer)
                        #endif
                    }
                }
            }
        }
    }
}

private struct ChatComposerDockBacking: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let isSoftwareKeyboardVisible: Bool
    #if canImport(UIKit)
    let onExtendedBottomMaxYChange: (CGFloat) -> Void
    #endif

    var body: some View {
        let opaque = isSoftwareKeyboardVisible || reduceTransparency || palette.reduceGlassEffects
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
    let dockInsetBridge: ChatFeatureView.ChatFloatingDockInsetBridge
    @State private var bottomDockOverlap: CGFloat = 0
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
            .contentMargins(.bottom, bottomDockOverlap, for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { geo in
                geo.frame(in: .named(ChatFeatureView.surfaceChromeSpace)).maxY
            } action: { maxY in
                dockInsetBridge.updateListMaxY(maxY)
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
