#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// The Mac table engine's surface: the same rows, overlays and controller wiring as the SwiftUI
/// list, drawn by `MacChatTableView`.
extension ChatFeatureView {
    var tableScrollSurface: some View {
        // Read once: each `activeMessages` read re-checks the memo inputs.
        let timeline = scene.activeMessages
        let rendered = renderWindow.visible(timeline, sessionKey: scene.activeSessionKey, including: renderTargetId)
        let rowContext = ChatMessageRowState.Context(store: store, scene: scene)
        let rows = ChatTableRow.timeline(
            messages: rendered,
            state: { rowContext.state(for: $0) },
            showsLoadOlder: scene.activeHasMoreMessages || rendered.startIndex > 0,
            isLoadingOlder: scene.isLoadingOlderMessages,
            showsConnectionWarning: !store.wsConnected && liveTurn.isActivelyRunning,
            showsLiveTurn: showsLiveTurn,
            error: store.chatError
        )
        let freshIds: Set<String> = reduceMotion ? [] : freshRows.freshIds(
            in: rendered, sessionKey: scene.activeSessionKey,
            isPending: { store.pendingOutgoing[$0] != nil }
        )
        let renderedStartIndex = rendered.startIndex
        let oldestId = rendered.first?.id
        return MacChatTableView(
            rows: rows,
            adapter: tableViewport,
            followsBottom: followsBottomOnSizeChange,
            freshIds: freshIds,
            reduceMotion: reduceMotion,
            rowContent: { row in
                tableRowContent(row, renderedStartIndex: renderedStartIndex, oldestId: oldestId)
            },
            onScrollPhase: { old, new in
                scroll.handle(.scrollPhaseChanged(old: old, new: new))
            },
            onScrollSample: { old, new in
                handleScrollSample(from: old, to: new, tracker: nil)
            }
        )
        .hcTopScrollEdgeBlur(isContentUnderBar: isContentUnderTopBar)
        .overlay(alignment: .bottom) { HCFooterFog(color: palette.canvas) }
        .environment(\.chatRowUIState, rowUIState)
        .modifier(ChatRowActionPresenter(action: $rowAction))
        .environment(\.chatRowPin, rowPin)
        .overlay(alignment: .bottom) {
            ChatScrollOverlay(scroll: scroll, showsLiveTurn: showsLiveTurn, horizontalPadding: horizontalPadding)
        }
        .onAppear {
            mountScrollSurface(tableViewport)
        }
    }

    /// One row of the table, laid out like the `LazyVStack` lays it out.
    func tableRowContent(_ row: ChatTableRow, renderedStartIndex: Int, oldestId: String?) -> AnyView {
        let content: AnyView
        switch row.kind {
        case .topSpacer, .bottomSpacer:
            content = AnyView(EmptyView())
        case .loadOlder:
            content = AnyView(loadOlderButton(renderedStartIndex: renderedStartIndex, oldestId: oldestId))
        case let .message(message, state):
            content = AnyView(
                ChatMessageRow(message: message, state: state).equatable()
                    // One container per message so UI tests can address a row by id.
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("chat-message-\(message.id)")
            )
        case .connectionWarning:
            content = AnyView(
                Label("实时输出已中断，重连后将同步", systemImage: "wifi.slash")
                    .font(.caption).foregroundStyle(palette.warning)
            )
        case .liveTurn:
            content = AnyView(ChatLiveStreamingTurnRow())
        case let .error(message):
            content = AnyView(ChatErrorBanner(message: message))
        }
        return AnyView(
            content
                .padding(.horizontal, horizontalPadding)
                .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
                .frame(maxWidth: .infinity)
        )
    }
}
#endif
