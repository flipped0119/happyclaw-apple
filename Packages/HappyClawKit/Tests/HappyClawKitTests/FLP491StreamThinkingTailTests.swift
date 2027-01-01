import Foundation
import HappyClawKit
import Testing

@Suite("FLP-491 StreamTurnReducer incremental thinking tail projection")
struct FLP491StreamThinkingTailTests {
    @Test("Incrementally maintains bounded 3-line thinking tail across multiple deltas and steps without concatenating full history")
    func incrementalThinkingTailAcrossDeltasAndSteps() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 1_000))

        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 1_000_000)
        for i in 1 ... 200 {
            reducer.apply(
                StreamEventPayload(eventType: "thinking_delta", text: "Step \(i): inspecting module\n"),
                nowMs: 1_000_000 + Double(i) * 10
            )
        }

        #expect(reducer.thinkingTailText == "Step 198: inspecting module\nStep 199: inspecting module\nStep 200: inspecting module")
        #expect(reducer.liveThinkingTailPreview == reducer.thinkingTailText)

        // Starting a second thinking step separates cleanly and updates the tail immediately.
        reducer.apply(StreamEventPayload(eventType: "thinking_end"), nowMs: 1_005_000)
        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 1_006_000)
        reducer.apply(
            StreamEventPayload(eventType: "thinking_delta", text: "Second phase conclusion"),
            nowMs: 1_006_100
        )
        #expect(reducer.thinkingTailText == "Step 199: inspecting module\nStep 200: inspecting module\nSecond phase conclusion")

        // Reset clears both full steps and incremental tail buffer.
        reducer.reset()
        #expect(reducer.thinkingTailText.isEmpty)
        #expect(reducer.liveThinkingTailPreview.isEmpty)
    }

    @Test("Rebuilds bounded thinking tail on stream_snapshot hydration and freezes cleanly on interrupt")
    func snapshotRebuildsThinkingTailAndFreezes() {
        var reducer = StreamTurnReducer()
        let snapshot = StreamSnapshotPayload(
            partialText: "Partial answer",
            thinkingText: "Line A\nLine B\nLine C\nLine D\nLine E",
            isThinking: true
        )
        reducer.applySnapshot(snapshot, nowMs: 2_000_000)
        #expect(reducer.thinkingTailText == "Line C\nLine D\nLine E")
        #expect(reducer.isActivelyRunning)

        // Trailing newline/space on a running snapshot is preserved when subsequent thinking deltas arrive.
        var trailingReducer = StreamTurnReducer()
        trailingReducer.applySnapshot(
            StreamSnapshotPayload(partialText: "", thinkingText: "First line\n", isThinking: true),
            nowMs: 2_000_000
        )
        trailingReducer.apply(
            StreamEventPayload(eventType: "thinking_delta", text: "Second line"),
            nowMs: 2_000_100
        )
        #expect(trailingReducer.thinkingTailText == "First line\nSecond line")

        reducer.freezeForInterrupt(at: 2_001_000)
        #expect(!reducer.isActivelyRunning)
        #expect(reducer.isInterrupted)
        #expect(reducer.shouldDisplayLiveTurn)
        #expect(reducer.liveThinkingTailPreview == "Line C\nLine D\nLine E")
    }
}
