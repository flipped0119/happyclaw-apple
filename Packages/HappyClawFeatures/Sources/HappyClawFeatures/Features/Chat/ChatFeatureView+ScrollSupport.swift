import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

extension ChatFeatureView {
    /// Whether the in-flight turn (streaming row, status bar) is shown below the history.
    var showsLiveTurn: Bool { liveTurn.isVisible }

    /// Wires the controller to this view's live state; closures read it when the controller asks.
    func bindScrollEnvironment(adapter: any ChatListViewportAdapter) {
        let scene = scene
        let store = store
        viewport.tailMessageId = { scene.activeMessages.last?.id }
        viewport.resolveRowKey = { ChatRowKeys.key(of: $0, in: scene.activeMessages) }
        scroll.attach(adapter)
        scroll.environment = ChatScrollEnvironment(
            messages: { scene.activeMessages },
            activeSessionKey: { scene.activeSessionKey },
            hasTrailingNonMessageContent: { scene.activeReducer.shouldDisplayLiveTurn || store.chatError != nil },
            isStreaming: { scene.activeReducer.isStreaming },
            initialPlacement: { store.initialScrollPlacement(for: $0) },
            rememberAnchor: { store.rememberReadAnchor($0, for: $1) },
            messagesForSession: { store.messagesBySessionKey[$0] ?? [] },
            reduceMotion: { [reduceMotion] in reduceMotion }
        )
        Self.syncReduceMotion(
            reduceMotion, viewport: viewport, scroll: scroll,
            tableViewport: tableViewport, collectionViewport: collectionViewport
        )
        scroll.onOlderPagingDragRetry = {
            retryOlderPagingOnDragStart()
        }
        #if os(macOS)
        scroll.environment.allowsIdleDeceleration = true
        #endif
    }

    /// Retries older-history pagination on a fresh user drag when the oldest rendered rows are
    /// already visible on screen (so UIKit `willDisplay` / SwiftUI `onAppear` would not re-fire).
    func retryOlderPagingOnDragStart() {
        let key = scene.activeSessionKey
        let messages = scene.activeMessages
        let rendered = renderWindow.visible(messages, sessionKey: key, including: renderTargetId)
        guard !rendered.isEmpty else { return }
        let hasMore = renderWindow.hiddenCount(messages, sessionKey: key, including: renderTargetId) > 0
            || scene.activeHasMoreMessages
        let oldestIds = Array(rendered.prefix(2).map(\.id))
        let visibleIds = Set(oldestIds.filter { scroll.adapter?.isOnScreen($0) == true })
        guard scroll.olderPagingBudget.shouldPrefetchOnDrag(
            hasMore: hasMore,
            isLoading: scene.isLoadingOlderMessages,
            oldestIds: oldestIds,
            visibleIds: visibleIds
        ), scroll.olderPagingBudget.begin(hasMore: hasMore, isLoading: scene.isLoadingOlderMessages) else {
            return
        }
        lastAutoPaginatedOldestId = oldestIds.first
        #if canImport(UIKit)
        if surfaceEngine == .collectionView {
            loadOlderInCollection(usingClaimedBudget: true)
            return
        }
        #endif
        loadOlderMessagesKeepingPosition(usingClaimedBudget: true)
    }

    func rememberedAnchorId() -> String? {
        guard let key = scene.activeSessionKey,
              case let .anchor(id) = store.initialScrollPlacement(for: key) else { return nil }
        return id
    }

    /// 改窗口；窗口真的变了就等新行进入视图树（`onChange(of: renderWindow)`）再执行 `then`。
    func updateRenderWindow(_ mutate: (inout ChatRenderWindow) -> Void, then: @escaping () -> Void) {
        var next = renderWindow
        mutate(&next)
        guard next != renderWindow else { return then() }
        afterWindowChange = then
        renderWindow = next
    }

    /// 回到底部空闲时收回过长的渲染窗口（见 `ChatRenderWindow.collapseToTail`），再贴底。
    /// 跳转目标已被看过，收回时不再保留它。
    func collapseRenderWindowIfIdle() {
        guard scroll.isNearBottom, !scroll.isUserScrolling, !liveTurn.isStreaming,
              !scene.isLoadingOlderMessages, afterWindowChange == nil else { return }
        var next = renderWindow
        guard next.collapseToTail(scene.activeMessages, sessionKey: scene.activeSessionKey) else { return }
        renderTargetId = nil
        afterWindowChange = { scroll.perform(.followBottom) }
        renderWindow = next
    }

    /// True when the oldest rendered messages are consecutive folded background task reports,
    /// triggering a larger upward paging step so history pagination does not stall.
    func oldestRowsAreFoldedBackground(in rendered: ArraySlice<ChatMessage>) -> Bool {
        let head = rendered.prefix(3)
        return head.count >= 2 && head.allSatisfy(\.isWorkItemInputReport)
    }

    /// Loads an older page and keeps the row the reader was looking at in place.
    func loadOlderMessagesKeepingPosition(usingClaimedBudget: Bool = false) {
        let anchorId = (scroll.adapter ?? activeListViewport).topVisibleId(in: scene.activeMessages)
        let ticket = scroll.beginPagination()
        let key = scene.activeSessionKey
        let rendered = renderWindow.visible(scene.activeMessages, sessionKey: key, including: renderTargetId)
        let pageStep = HCChatOlderPagingBudget.pageStep(
            oldestIsFoldedBackground: oldestRowsAreFoldedBackground(in: rendered)
        )
        // 本地还有未渲染的更早消息时先放出它们，不走网络。
        let keepPosition = {
            if usingClaimedBudget { scroll.olderPagingBudget.finish() }
            if let anchorId { scroll.finishPagination(ticket, anchorId: anchorId) }
        }
        if renderWindow.hiddenCount(scene.activeMessages, sessionKey: key, including: renderTargetId) > 0 {
            updateRenderWindow({ $0.revealOlder(scene.activeMessages, sessionKey: key, including: renderTargetId, pageSize: pageStep) }, then: keepPosition)
            return
        }
        Task {
            await scene.loadOlderMessages()
            guard scene.activeSessionKey == key else {
                if usingClaimedBudget { scroll.olderPagingBudget.finish() }
                return
            }
            updateRenderWindow({ $0.revealAll(scene.activeMessages, sessionKey: key, pageSize: pageStep) }, then: keepPosition)
        }
    }
}
