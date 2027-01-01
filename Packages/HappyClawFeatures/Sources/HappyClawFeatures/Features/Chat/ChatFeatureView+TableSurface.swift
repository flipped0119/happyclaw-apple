#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import SwiftUI
import HappyClawChatUI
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
        let keyedRendered = ChatRowKeys.keyedSlice(of: timeline, startIndex: rendered.startIndex)
        let rowKeyByMessageId = Dictionary(keyedRendered.map { ($0.message.id, $0.id) }, uniquingKeysWith: { first, _ in first })
        let rowContext = ChatMessageRowState.Context(store: store, scene: scene)
        let rowUI = rowUIState
        let rows = ChatTableRow.timeline(
            messages: rendered,
            renderedStartIndex: rendered.startIndex,
            rowKeyOf: { rowKeyByMessageId[$0.id] ?? $0.sendKey },
            state: { rowContext.state(for: $0) },
            showsLoadOlder: scene.activeHasMoreMessages || rendered.startIndex > 0,
            isLoadingOlder: scene.isLoadingOlderMessages,
            showsConnectionWarning: !store.wsConnected && liveTurn.isActivelyRunning,
            showsLiveTurn: showsLiveTurn,
            error: store.chatError,
            splitLongAnswers: true,
            isCodeExpanded: { rowKey, partKey, fingerprint in
                rowUI.isCodeExpanded(ChatRowUIStateStore.key(scope: rowKey, part: partKey), fingerprint: fingerprint)
            }
        )
        let freshIds: Set<String> = reduceMotion ? [] : freshRows.freshIds(
            in: keyedRendered, sessionKey: scene.activeSessionKey,
            isPending: { store.pendingOutgoing[$0] != nil }
        )
        return MacChatTableView(
            rows: rows,
            adapter: tableViewport,
            followsBottom: followsBottomOnSizeChange,
            freshIds: freshIds,
            reduceMotion: reduceMotion,
            rowContent: { tableRowContent($0) },
            onScrollPhase: { old, new in
                scroll.handle(.scrollPhaseChanged(old: old, new: new))
            },
            onScrollSample: { old, new in
                handleScrollSample(from: old, to: new, tracker: nil)
            },
            onStreamingGlanceThresholdCrossed: {
                scroll.disengageStreamingGlanceIfBeyondThreshold()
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

    /// One row of the table, laid out like the `LazyVStack` lays it out. The load-older row reads
    /// its pagination inputs from the row itself: a cell showing an equal row is not rebuilt.
    func tableRowContent(_ row: ChatTableRow) -> AnyView {
        let content: AnyView
        if case let .loadOlder(isLoading, oldestId, renderedStartIndex) = row.kind {
            content = AnyView(loadOlderButton(isLoading: isLoading, renderedStartIndex: renderedStartIndex, oldestId: oldestId))
        } else if case let .messagePart(_, _, part, _, _) = row.kind {
            // `ChatMessageRow` applies negative `partTopInset` for UICollectionView's fixed 16pt
            // inter-group spacing; Mac `ChatTableRow` already sets exact `spacingBelow` per part,
            // so neutralize the negative top inset to keep each `NSTableRowView` strictly non-overlapping.
            let compensation = -ChatMessageRow.partTopInset(part)
            let base = row.listContent.map(listRowView) ?? AnyView(EmptyView())
            content = compensation > 0 ? AnyView(base.padding(.top, compensation)) : base
        } else {
            content = row.listContent.map(listRowView) ?? AnyView(EmptyView())
        }
        return AnyView(
            content
                .frame(maxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
                .padding(.horizontal, horizontalPadding)
                .frame(maxWidth: .infinity)
        )
    }
}
#endif
