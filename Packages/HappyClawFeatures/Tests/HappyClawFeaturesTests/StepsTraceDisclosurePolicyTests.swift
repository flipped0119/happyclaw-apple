import Foundation
import Testing
import HappyClawKit
@testable import HappyClawFeatures

@Suite("StepsTraceDisclosurePolicy")
struct StepsTraceDisclosurePolicyTests {
    private func makeTool(_ id: String, status: StepStatus = .done) -> StreamingStep {
        StreamingStep(id: id, kind: .tool, status: status, title: "Bash", toolName: "Bash")
    }

    private func makeTask(_ id: String, status: StepStatus = .done) -> StreamingStep {
        StreamingStep(id: id, kind: .task, status: status, title: "Task \(id)", taskId: id)
    }

    @Test("Collapsing hides both regular steps and background tasks while keeping totals")
    func collapsedHidesToolsAndTasks() {
        let steps: [StreamingStep] = [
            makeTool("t1"),
            makeTask("bg1", status: .done),
            makeTask("bg2", status: .error),
            makeTask("bg3", status: .running),
        ]

        let slice = StepsTraceDisclosurePolicy.slice(
            steps: steps,
            isExpanded: false,
            showAllSteps: true,
            showAllTasks: true
        )

        #expect(slice.visibleSteps.isEmpty)
        #expect(slice.visibleTasks.isEmpty)
        #expect(slice.hiddenOlderStepCount == 0)
        #expect(slice.hiddenOlderTaskCount == 0)
        #expect(slice.totalStepCount == 1)
        #expect(slice.totalTaskCount == 3)
    }

    @Test("Expanded long task list keeps running tasks and most recent finished tasks in original order")
    func expandedCapsFinishedTasksWhileKeepingRunning() {
        let steps: [StreamingStep] = [
            makeTask("bg0", status: .running), // early running task must stay visible
            makeTask("bg1", status: .done),
            makeTask("bg2", status: .error),
            makeTask("bg3", status: .done),
            makeTask("bg4", status: .done),
            makeTask("bg5", status: .done),
            makeTask("bg6", status: .error),
            makeTask("bg7", status: .done),
        ]

        let capped = StepsTraceDisclosurePolicy.slice(
            steps: steps,
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: false,
            defaultTaskLimit: 5
        )

        #expect(capped.totalTaskCount == 8)
        #expect(capped.hiddenOlderTaskCount == 3)
        #expect(capped.visibleTasks.map(\.step.id) == ["bg0", "bg4", "bg5", "bg6", "bg7"])
        #expect(capped.visibleTasks.map(\.originalIndex) == [0, 4, 5, 6, 7])

        let expandedAll = StepsTraceDisclosurePolicy.slice(
            steps: steps,
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: true,
            defaultTaskLimit: 5
        )
        #expect(expandedAll.hiddenOlderTaskCount == 0)
        #expect(expandedAll.visibleTasks.map(\.step.id) == steps.map(\.id))
        #expect(expandedAll.visibleTasks.map(\.originalIndex) == Array(0..<8))
    }

    @Test("More running tasks than limit still shows every running task and only hides finished ones")
    func runningTasksNeverHiddenEvenOverLimit() {
        let steps: [StreamingStep] = [
            makeTask("done-1", status: .done),
            makeTask("run-1", status: .running),
            makeTask("run-2", status: .running),
            makeTask("done-2", status: .error),
            makeTask("run-3", status: .running),
            makeTask("run-4", status: .running),
        ]

        let slice = StepsTraceDisclosurePolicy.slice(
            steps: steps,
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: false,
            defaultTaskLimit: 3
        )

        #expect(slice.visibleTasks.map(\.step.id) == ["run-1", "run-2", "run-3", "run-4"])
        #expect(slice.visibleTasks.map(\.originalIndex) == [1, 2, 4, 5])
        #expect(slice.hiddenOlderTaskCount == 2)
    }

    @Test("Regular steps keep latest default limit and expand cleanly")
    func regularStepsTailCap() {
        let steps = (0..<7).map { makeTool("tool-\($0)") }

        let capped = StepsTraceDisclosurePolicy.slice(
            steps: steps,
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: false,
            defaultStepLimit: 5
        )
        #expect(capped.totalStepCount == 7)
        #expect(capped.hiddenOlderStepCount == 2)
        #expect(capped.visibleSteps.map(\.id) == ["tool-2", "tool-3", "tool-4", "tool-5", "tool-6"])

        let all = StepsTraceDisclosurePolicy.slice(
            steps: steps,
            isExpanded: true,
            showAllSteps: true,
            showAllTasks: false,
            defaultStepLimit: 5
        )
        #expect(all.hiddenOlderStepCount == 0)
        #expect(all.visibleSteps.count == 7)
    }

    @Test("Live turn scope isolates sessions and turns while persisting collapse across cell rebuilds")
    @MainActor
    func liveTurnScopeAndPersistence() throws {
        let t1 = Date(timeIntervalSince1970: 1_765_000_000)
        let t2 = Date(timeIntervalSince1970: 1_765_000_060)

        #expect(StepsTraceDisclosurePolicy.liveTurnScope(sessionId: "s1", startedAt: nil) == nil)
        let scopeA1 = try #require(StepsTraceDisclosurePolicy.liveTurnScope(sessionId: "s1", startedAt: t1))
        let scopeA2 = try #require(StepsTraceDisclosurePolicy.liveTurnScope(sessionId: "s1", startedAt: t2))
        let scopeB1 = try #require(StepsTraceDisclosurePolicy.liveTurnScope(sessionId: "s2", startedAt: t1))
        #expect(scopeA1 != scopeA2)
        #expect(scopeA1 != scopeB1)

        let store = ChatRowUIStateStore()
        let keyA1 = ChatRowUIStateStore.key(scope: scopeA1, part: "streamingToolsCollapsed")
        let keyA2 = ChatRowUIStateStore.key(scope: scopeA2, part: "streamingToolsCollapsed")

        // Default is expanded (collapsed == false)
        #expect(store.isOn(keyA1) == false)
        // User collapses during turn 1
        store.set(keyA1, true)
        #expect(store.isOn(keyA1) == true)
        // New turn starts expanded again
        #expect(store.isOn(keyA2) == false)
    }
}
