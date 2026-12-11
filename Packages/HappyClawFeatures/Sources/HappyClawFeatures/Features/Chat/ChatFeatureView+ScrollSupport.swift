import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

extension ChatFeatureView {
    /// Whether the in-flight turn (streaming row, status bar) is shown below the history.
    var showsLiveTurn: Bool { scene.activeReducer.shouldDisplayLiveTurn }

    /// Wires the controller to this view's live state; closures read it when the controller asks.
    func bindScrollEnvironment() {
        let scene = scene
        let store = store
        viewport.tailMessageId = { scene.activeMessages.last?.id }
        scroll.attach(viewport)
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
        Self.syncReduceMotion(reduceMotion, viewport: viewport, scroll: scroll)
        #if os(macOS)
        scroll.environment.allowsIdleDeceleration = true
        #endif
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

    /// Loads an older page and keeps the row the reader was looking at in place.
    func loadOlderMessagesKeepingPosition() {
        let anchorId = viewport.topVisibleId(in: scene.activeMessages)
        let ticket = scroll.beginPagination()
        let key = scene.activeSessionKey
        // 本地还有未渲染的更早消息时先放出它们，不走网络。
        let keepPosition = { if let anchorId { scroll.finishPagination(ticket, anchorId: anchorId) } }
        if renderWindow.hiddenCount(scene.activeMessages, sessionKey: key, including: renderTargetId) > 0 {
            updateRenderWindow({ $0.revealOlder(scene.activeMessages, sessionKey: key, including: renderTargetId) }, then: keepPosition)
            return
        }
        Task {
            await scene.loadOlderMessages()
            guard scene.activeSessionKey == key else { return }
            updateRenderWindow({ $0.revealAll(scene.activeMessages, sessionKey: key) }, then: keepPosition)
        }
    }
}
