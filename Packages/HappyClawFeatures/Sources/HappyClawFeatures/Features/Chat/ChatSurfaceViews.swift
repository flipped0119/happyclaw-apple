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

/// Combines the bottom canvas fog and floating scroll overlay into a single `.overlay` modifier
/// to trim SwiftUI Debug generic type depth around the chat scroll surface.
struct ChatScrollBottomOverlays: View {
    @Environment(\.hcPalette) private var palette
    let scroll: ChatScrollController
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    var hideJumpButton: Bool = false

    var body: some View {
        ZStack(alignment: .bottom) {
            HCFooterFog(color: palette.canvas)
            ChatScrollOverlay(
                scroll: scroll,
                showsLiveTurn: showsLiveTurn,
                horizontalPadding: horizontalPadding,
                hideJumpButton: hideJumpButton
            )
        }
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
#endif

/// Concrete non-generic wrapper for the bottom dock (`BackgroundWorkDockView`, approval banner,
/// compact floating cluster / `GlassChatComposer`), preventing `ChatFeatureView.body` from
/// absorbing the entire composer modifier chain into its Debug stack frame.
struct ChatBottomInsetDockView: View {
    let scene: SceneSession
    let scroll: ChatScrollController
    let compactFloating: HCCompactFloatingController
    let horizontalPadding: CGFloat
    let composerHorizontalPadding: CGFloat
    let isKeyboardActive: Bool
    let isSoftwareKeyboardCoveringComposer: Bool
    let isCompactFloatingCollapsed: Bool
    let centersComposer: Bool
    let centeredComposerLift: CGFloat
    let reduceMotion: Bool
    @Binding var isComposerFocused: Bool
    @Binding var composerHeight: CGFloat

    var body: some View {
        @Bindable var bindableCompactFloating = compactFloating
        VStack(spacing: 0) {
            // Unified background work dock (delegated Workers + SDK background tasks) above composer.
            // Self-hiding and observation-isolated, and kept mounted across compact composer collapse
            // so inline worker follow-up drafts and expansion state are never destroyed.
            BackgroundWorkDockView(isKeyboardActive: isKeyboardActive)
                .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
                .padding(.horizontal, horizontalPadding)
                .frame(maxWidth: .infinity)

            // Leaf view reading `workItemsStore` directly so `ChatFeatureView.body` stays
            // unsubscribed from full `workItems` updates while keeping approvals pinned above composer.
            WorkItemApprovalComposerBanner(horizontalPadding: composerHorizontalPadding)

            if isCompactFloatingCollapsed {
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
                .padding(.top, 6)
                .padding(.bottom, 10)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
                #else
                Color.clear
                    .frame(height: 60)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                #endif
            } else {
                VStack(spacing: 0) {
                    GlassChatComposer(
                        isComposerFocused: $isComposerFocused,
                        isKeyboardActive: isKeyboardActive,
                        isSoftwareKeyboardVisible: isSoftwareKeyboardCoveringComposer,
                        pendingCompactAttachAction: $bindableCompactFloating.pendingAttachAction,
                        isComposerModalPresented: $bindableCompactFloating.isComposerModalPresented
                    )
                    .frame(maxWidth: HCReadingColumnPolicy.composerMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
                    .padding(.horizontal, composerHorizontalPadding)
                    .padding(.top, 4)
                    .padding(.bottom, isKeyboardActive ? 4 : 0)
                    // Only the macOS centred composer reads these heights; on iOS they changed every
                    // keyboard frame and re-rendered the page for nothing, so iOS reports a constant.
                    .onGeometryChange(for: CGFloat.self) { ChatFeatureView.macOnlyHeight($0) } action: { composerHeight = $0 }
                    .padding(.bottom, centeredComposerLift)
                    .frame(maxWidth: .infinity)
                    .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: centersComposer)
                    .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: scene.activeFollowUps.count)
                }
                .background { ChatComposerDockBacking() }
            }
        }
    }
}

private struct ChatComposerDockBacking: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        palette.canvas
            .opacity((reduceTransparency || palette.reduceGlassEffects) ? 1 : 0)
            .ignoresSafeArea(edges: .bottom)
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
    let isContentUnderTopBar: Bool
    let showsLiveTurn: Bool
    let horizontalPadding: CGFloat
    let hideJumpButton: Bool
    let onAppear: () -> Void

    var body: some View {
        ChatCollectionList(
            model: model,
            adapter: adapter,
            callbacks: callbacks
        )
        // Scroll under the navigation bar like the SwiftUI `ScrollView`; UIKit insets the content.
        .ignoresSafeArea(.container, edges: .top)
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
        .overlay(alignment: .bottom) {
            ChatScrollBottomOverlays(
                scroll: scroll,
                showsLiveTurn: showsLiveTurn,
                horizontalPadding: horizontalPadding,
                hideJumpButton: hideJumpButton
            )
        }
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
    let content: () -> AnyView
    let onScrollSample: (ScrollSample, ScrollSample) -> Void
    let onAppearWithProxy: (ScrollViewProxy) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                content()
            }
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
            .overlay(alignment: .bottom) {
                ChatScrollBottomOverlays(
                    scroll: scroll,
                    showsLiveTurn: showsLiveTurn,
                    horizontalPadding: horizontalPadding,
                    hideJumpButton: hideJumpButton
                )
            }
            .onAppear {
                onAppearWithProxy(proxy)
            }
        }
    }
}
