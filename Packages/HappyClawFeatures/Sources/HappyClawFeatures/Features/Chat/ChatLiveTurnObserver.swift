import Observation
import SwiftUI
import HappyClawKit

/// The few facts about the live turn that the chat page's own layout needs.
///
/// The reducer is a value that changes on every streamed token. Reading it in
/// `ChatFeatureView.body` re-evaluated the whole page (the message window, the composer dock)
/// per token. `ChatLiveTurnObserver` reads narrow slices from the active session's `LiveTurnCell`
/// and republishes only these flags, so background sessions and `thinking_delta` chunks never
/// invalidate the page or unrelated leaf views.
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

/// Changes whenever a token, a step, or workflow run structure lands, which is when the scroll follower must react.
struct ChatLiveTurnDelta: Equatable {
    var textCount: Int
    var stepCount: Int
    var workflowRunCount: Int
    var workflowAgentCount: Int

    init(reducer: StreamTurnReducer) {
        textCount = reducer.partialTextCount
        stepCount = reducer.steps.count
        workflowRunCount = reducer.workflowRuns.count
        workflowAgentCount = reducer.workflowRuns.reduce(0) { $0 + $1.agents.count }
    }
}

/// Narrow projection consumed by `RunStatusBar` so `thinking_delta` and `text_delta` updates
/// that leave the phase and timestamps unchanged do not invalidate the floating pill.
struct ChatLiveRunStatusState: Equatable {
    var phaseLabel = "思考中"
    var isInterrupted = false
    var runStartedAt: Date?
    var interruptedAt: Date?

    init() {}

    init(reducer: StreamTurnReducer) {
        phaseLabel = reducer.phaseLabel
        isInterrupted = reducer.isInterrupted
        runStartedAt = reducer.runStartedAt
        interruptedAt = reducer.interruptedAt
    }
}

/// Per-session observable live-turn slot so mutations in one session never notify observers
/// bound to another session, and narrow leaf views subscribe only to the slice they display.
@MainActor
@Observable
final class LiveTurnCell {
    private(set) var reducer: StreamTurnReducer
    private(set) var turnState: ChatLiveTurnState
    private(set) var scrollDelta: ChatLiveTurnDelta
    private(set) var todos: [TodoItem]
    private(set) var workflowRuns: [WorkflowRunSnapshot]
    private(set) var workflowExclusionIds: Set<String>
    private(set) var workflowLastActivityByTaskId: [String: TimeInterval]
    private(set) var statusState: ChatLiveRunStatusState

    init(reducer: StreamTurnReducer = StreamTurnReducer()) {
        self.reducer = reducer
        self.turnState = ChatLiveTurnState(reducer: reducer)
        self.scrollDelta = ChatLiveTurnDelta(reducer: reducer)
        self.todos = reducer.todos
        self.workflowRuns = reducer.workflowRuns
        self.workflowExclusionIds = StreamingTurnRow.workflowTaskIDs(for: reducer.workflowRuns)
        self.workflowLastActivityByTaskId = reducer.workflowLastActivityByTaskId
        self.statusState = ChatLiveRunStatusState(reducer: reducer)
    }

    func update(with next: StreamTurnReducer) {
        guard reducer != next else { return }
        reducer = next
        let nextTurnState = ChatLiveTurnState(reducer: next)
        if turnState != nextTurnState { turnState = nextTurnState }
        let nextDelta = ChatLiveTurnDelta(reducer: next)
        if scrollDelta != nextDelta { scrollDelta = nextDelta }
        if todos != next.todos { todos = next.todos }
        if workflowRuns != next.workflowRuns {
            workflowRuns = next.workflowRuns
            let nextExclusionIds = StreamingTurnRow.workflowTaskIDs(for: next.workflowRuns)
            if workflowExclusionIds != nextExclusionIds {
                workflowExclusionIds = nextExclusionIds
            }
            let nextActivity = next.workflowLastActivityByTaskId
            if workflowLastActivityByTaskId != nextActivity {
                workflowLastActivityByTaskId = nextActivity
            }
        }
        let nextStatus = ChatLiveRunStatusState(reducer: next)
        if statusState != nextStatus { statusState = nextStatus }
    }
}

/// Invisible leaf that owns the narrow dependency on the active session's live turn transitions.
struct ChatLiveTurnObserver: View {
    @Environment(SceneSession.self) private var scene
    @Binding var state: ChatLiveTurnState
    /// A token or a step arrived.
    var onDelta: () -> Void

    var body: some View {
        let turnState = scene.activeLiveTurnState
        let delta = scene.activeLiveTurnDelta
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: turnState, initial: true) { _, value in
                if state != value { state = value }
            }
            .onChange(of: delta) { _, _ in onDelta() }
    }
}

/// The live turn row, reading the active session's reducer and narrow workflowRuns slice in its own body.
struct ChatLiveStreamingTurnRow: View {
    @Environment(SceneSession.self) private var scene

    var body: some View {
        StreamingTurnRow(
            reducer: scene.activeReducer,
            isStopping: scene.isActiveSessionStopping,
            sessionKey: scene.activeSessionKey,
            workflowRuns: scene.activeWorkflowRuns,
            workflowExclusionIds: scene.activeWorkflowExclusionIds,
            workflowLastActivityByTaskId: scene.activeWorkflowLastActivityByTaskId
        )
    }
}

/// The floating run status, reading only phase/timestamps in its own body.
struct ChatLiveRunStatusBar: View {
    @Environment(SceneSession.self) private var scene

    var body: some View {
        RunStatusBar(status: scene.activeLiveRunStatus, isStopping: scene.isActiveSessionStopping)
    }
}
