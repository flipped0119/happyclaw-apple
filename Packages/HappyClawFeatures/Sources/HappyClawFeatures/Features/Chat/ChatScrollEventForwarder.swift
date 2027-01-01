import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit

/// Sibling `.background` observer forwarding conversation and layout changes to `ChatScrollController`
/// once for whichever scroll surface engine is active, instead of wrapping each branch of the 3-way
/// engine `switch` in nine nested `.onChange` modifiers.
struct ChatScrollEventForwarder: View {
    let store: AppStore
    let scene: SceneSession
    let scroll: ChatScrollController
    let viewport: SwiftUIChatViewportAdapter
    let tableViewport: TableChatViewportAdapter
    let collectionViewport: CollectionChatViewportAdapter
    let renderWindow: ChatRenderWindow
    let renderTargetId: String?
    let showsLiveTurn: Bool
    let isStreaming: Bool
    let reduceMotion: Bool
    let isKeyboardActive: Bool
    let onRenderWindowChanged: () -> Void
    let onStreamingStopped: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background {
                ChatScrollTriggersForwarder(
                    store: store,
                    scene: scene,
                    scroll: scroll,
                    viewport: viewport,
                    tableViewport: tableViewport,
                    collectionViewport: collectionViewport,
                    renderWindow: renderWindow,
                    isStreaming: isStreaming,
                    reduceMotion: reduceMotion,
                    isKeyboardActive: isKeyboardActive,
                    onRenderWindowChanged: onRenderWindowChanged,
                    onStreamingStopped: onStreamingStopped
                )
            }
            .background {
                ChatScrollTimelineForwarder(
                    scene: scene,
                    scroll: scroll,
                    renderWindow: renderWindow,
                    renderTargetId: renderTargetId,
                    showsLiveTurn: showsLiveTurn
                )
            }
    }
}

private struct ChatScrollTriggersForwarder: View {
    let store: AppStore
    let scene: SceneSession
    let scroll: ChatScrollController
    let viewport: SwiftUIChatViewportAdapter
    let tableViewport: TableChatViewportAdapter
    let collectionViewport: CollectionChatViewportAdapter
    let renderWindow: ChatRenderWindow
    let isStreaming: Bool
    let reduceMotion: Bool
    let isKeyboardActive: Bool
    let onRenderWindowChanged: () -> Void
    let onStreamingStopped: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: renderWindow) { _, _ in
                onRenderWindowChanged()
            }
            .onChange(of: scene.scrollToBottomTrigger) { _, _ in
                scroll.handle(.userRequestedBottom)
            }
            .onChange(of: scene.contentPlacementTrigger) { _, _ in
                scroll.handle(.placementRequested)
            }
            .onChange(of: isStreaming) { _, streaming in
                scroll.handle(.streamingChanged(isStreaming: streaming))
                if !streaming { onStreamingStopped() }
            }
            .onChange(of: reduceMotion) { _, value in
                ChatFeatureView.syncReduceMotion(
                    value,
                    viewport: viewport,
                    scroll: scroll,
                    tableViewport: tableViewport,
                    collectionViewport: collectionViewport
                )
            }
            .onChange(of: isKeyboardActive) { _, active in
                store.isChatKeyboardActive = active
                scroll.handle(.keyboardChanged(isActive: active))
            }
    }
}

/// Isolated observer computing `ChatTimelineShape` and tracking tail-message / follow-up arrivals
/// outside `ChatFeatureView.body`.
private struct ChatScrollTimelineForwarder: View {
    let scene: SceneSession
    let scroll: ChatScrollController
    let renderWindow: ChatRenderWindow
    let renderTargetId: String?
    let showsLiveTurn: Bool

    var body: some View {
        let messages = scene.activeMessages
        let sessionKey = scene.activeSessionKey
        let timelineShape = ChatTimelineShape(
            sessionKey: sessionKey,
            rendered: renderWindow.visible(messages, sessionKey: sessionKey, including: renderTargetId),
            showsLiveTurn: showsLiveTurn
        )
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: messages.last?.id) { oldTailId, newTailId in
                scroll.handle(.messagesArrived(oldTailId: oldTailId, newTailId: newTailId))
                let tail = scene.activeMessages.last
                if HCInteractionTimingPolicy.shouldEndMessageSendOnTailChange(
                    oldTailId: oldTailId,
                    newTailId: newTailId,
                    newTailIsFromAssistant: tail?.isFromMe,
                    matchesLocalPendingDraft: scene.isLocalOutgoingTailMessage(tail)
                ) {
                    HCInteractionTiming.endAfterFirstFrame(.messageSend, scope: scene.timingScope)
                }
            }
            .onChange(of: timelineShape) { old, new in
                if ChatTimelineShape.isReshaped(from: old, to: new) {
                    scroll.handle(.timelineReshaped)
                }
            }
            .onChange(of: scene.activeFollowUps.count) { oldCount, newCount in
                if HCInteractionTimingPolicy.shouldEndMessageSendOnFollowUpCountChange(
                    oldCount: oldCount,
                    newCount: newCount
                ) {
                    HCInteractionTiming.endAfterFirstFrame(.messageSend, scope: scene.timingScope)
                }
            }
    }
}
