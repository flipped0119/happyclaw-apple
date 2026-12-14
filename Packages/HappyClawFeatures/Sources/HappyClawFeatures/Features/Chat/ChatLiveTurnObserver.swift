import SwiftUI
import HappyClawKit

/// The few facts about the live turn that the chat page's own layout needs.
///
/// The reducer is a value that changes on every streamed token. Reading it in
/// `ChatFeatureView.body` re-evaluated the whole page (the message window, the composer dock)
/// per token. `ChatLiveTurnObserver` reads it in a leaf and republishes only these flags, so
/// the page re-renders on transitions; the live row and the status bar read the reducer
/// themselves.
struct ChatLiveTurnState: Equatable {
    var isVisible = false
    var isActivelyRunning = false
    var isStreaming = false

    init() {}

    init(reducer: StreamTurnReducer) {
        isVisible = reducer.shouldDisplayLiveTurn
        isActivelyRunning = reducer.isActivelyRunning
        isStreaming = reducer.isStreaming
    }
}

/// Changes whenever a token or a step lands, which is when the scroll follower must react.
struct ChatLiveTurnDelta: Equatable {
    var textCount: Int
    var stepCount: Int

    init(reducer: StreamTurnReducer) {
        textCount = reducer.partialTextCount
        stepCount = reducer.steps.count
    }
}

/// Invisible leaf that owns the per-token dependency on the active reducer.
struct ChatLiveTurnObserver: View {
    @Environment(SceneSession.self) private var scene
    @Binding var state: ChatLiveTurnState
    /// A token or a step arrived.
    var onDelta: () -> Void

    var body: some View {
        let reducer = scene.activeReducer
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: ChatLiveTurnState(reducer: reducer), initial: true) { _, value in
                if state != value { state = value }
            }
            .onChange(of: ChatLiveTurnDelta(reducer: reducer)) { _, _ in onDelta() }
    }
}

/// The live turn row, reading the reducer in its own body.
struct ChatLiveStreamingTurnRow: View {
    @Environment(SceneSession.self) private var scene

    var body: some View {
        StreamingTurnRow(
            reducer: scene.activeReducer,
            isStopping: scene.isActiveSessionStopping,
            sessionKey: scene.activeSessionKey
        )
    }
}

/// The floating run status, reading the reducer in its own body.
struct ChatLiveRunStatusBar: View {
    @Environment(SceneSession.self) private var scene

    var body: some View {
        RunStatusBar(reducer: scene.activeReducer, isStopping: scene.isActiveSessionStopping)
    }
}
