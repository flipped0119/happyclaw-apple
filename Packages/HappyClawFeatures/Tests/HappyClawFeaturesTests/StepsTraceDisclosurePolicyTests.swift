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
        #expect(slice.canCollapseTasks == false)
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
        #expect(capped.canCollapseTasks == false)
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
        #expect(expandedAll.canCollapseTasks == true)
        #expect(expandedAll.visibleTasks.map(\.step.id) == steps.map(\.id))
        #expect(expandedAll.visibleTasks.map(\.originalIndex) == Array(0..<8))
    }

    @Test("More running tasks than limit still shows every running task and hides only finished ones")
    func runningTasksNeverHiddenEvenOverLimit() {
        let steps: [StreamingStep] = [
            makeTask("done-1", status: .done),
            makeTask("run-1", status: .running),
            makeTask("run-2", status: .running),
            makeTask("done-2", status: .error),
            makeTask("run-3", status: .running),
            makeTask("run-4", status: .running),
        ]

        let capped = StepsTraceDisclosurePolicy.slice(
            steps: steps,
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: false,
            defaultTaskLimit: 3
        )
        #expect(capped.visibleTasks.map(\.step.id) == ["run-1", "run-2", "run-3", "run-4"])
        #expect(capped.visibleTasks.map(\.originalIndex) == [1, 2, 4, 5])
        #expect(capped.hiddenOlderTaskCount == 2)
        #expect(capped.canCollapseTasks == false)

        let expandedAll = StepsTraceDisclosurePolicy.slice(
            steps: steps,
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: true,
            defaultTaskLimit: 3
        )
        #expect(expandedAll.canCollapseTasks == true)

        // When every task is running, collapsing back would hide nothing so no collapse button should appear.
        let allRunning = (0..<6).map { makeTask("run-\($0)", status: .running) }
        let allRunningCapped = StepsTraceDisclosurePolicy.slice(
            steps: allRunning,
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: false,
            defaultTaskLimit: 3
        )
        #expect(allRunningCapped.hiddenOlderTaskCount == 0)
        #expect(allRunningCapped.visibleTasks.count == 6)

        let allRunningExpanded = StepsTraceDisclosurePolicy.slice(
            steps: allRunning,
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: true,
            defaultTaskLimit: 3
        )
        #expect(allRunningExpanded.canCollapseTasks == false)
    }

    @Test("Regular steps, exact limit boundary, empty input, mixed input, and non-positive limits")
    func boundariesAndMixedSteps() {
        let empty = StepsTraceDisclosurePolicy.slice(
            steps: [],
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: false
        )
        #expect(empty.visibleSteps.isEmpty)
        #expect(empty.visibleTasks.isEmpty)
        #expect(empty.hiddenOlderStepCount == 0)
        #expect(empty.hiddenOlderTaskCount == 0)
        #expect(empty.canCollapseTasks == false)

        // Exact limit (5) hides nothing
        let exactTools = (0..<5).map { makeTool("tool-\($0)") }
        let exactTasks = (0..<5).map { makeTask("task-\($0)", status: .done) }
        let mixedExact = StepsTraceDisclosurePolicy.slice(
            steps: exactTools + exactTasks,
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: false,
            defaultStepLimit: 5,
            defaultTaskLimit: 5
        )
        #expect(mixedExact.visibleSteps.count == 5)
        #expect(mixedExact.hiddenOlderStepCount == 0)
        #expect(mixedExact.visibleTasks.count == 5)
        #expect(mixedExact.hiddenOlderTaskCount == 0)
        #expect(mixedExact.canCollapseTasks == false)

        // Non-positive limits clamp safely to 1
        let clamped = StepsTraceDisclosurePolicy.slice(
            steps: (0..<3).map { makeTool("t\($0)") } + (0..<3).map { makeTask("k\($0)") },
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: false,
            defaultStepLimit: 0,
            defaultTaskLimit: -2
        )
        #expect(clamped.visibleSteps.map(\.id) == ["t2"])
        #expect(clamped.hiddenOlderStepCount == 2)
        #expect(clamped.visibleTasks.map(\.step.id) == ["k2"])
        #expect(clamped.hiddenOlderTaskCount == 2)

        // Regular steps tail cap + full expansion
        let sevenTools = (0..<7).map { makeTool("tool-\($0)") }
        let capped = StepsTraceDisclosurePolicy.slice(
            steps: sevenTools,
            isExpanded: true,
            showAllSteps: false,
            showAllTasks: false,
            defaultStepLimit: 5
        )
        #expect(capped.hiddenOlderStepCount == 2)
        #expect(capped.visibleSteps.map(\.id) == ["tool-2", "tool-3", "tool-4", "tool-5", "tool-6"])

        let all = StepsTraceDisclosurePolicy.slice(
            steps: sevenTools,
            isExpanded: true,
            showAllSteps: true,
            showAllTasks: false,
            defaultStepLimit: 5
        )
        #expect(all.hiddenOlderStepCount == 0)
        #expect(all.visibleSteps.count == 7)
    }

    @Test("Live turn scope uses millisecond precision, guards extreme dates, and persists across rebuilds")
    @MainActor
    func liveTurnScopeAndPersistence() throws {
        let t1 = Date(timeIntervalSince1970: 1_765_000_000.100)
        let t1LaterSameSecond = Date(timeIntervalSince1970: 1_765_000_000.650)

        #expect(StepsTraceDisclosurePolicy.liveTurnScope(sessionKey: "ws#s1", startedAt: nil) == nil)
        #expect(StepsTraceDisclosurePolicy.liveTurnScope(sessionKey: "ws#s1", startedAt: Date(timeIntervalSince1970: .nan)) == nil)
        #expect(StepsTraceDisclosurePolicy.liveTurnScope(sessionKey: "ws#s1", startedAt: Date(timeIntervalSince1970: .infinity)) == nil)
        #expect(StepsTraceDisclosurePolicy.liveTurnScope(sessionKey: "ws#s1", startedAt: Date(timeIntervalSince1970: 1e20)) == nil)

        let noSessionNil = try #require(StepsTraceDisclosurePolicy.liveTurnScope(sessionKey: nil, startedAt: t1))
        let noSessionEmpty = try #require(StepsTraceDisclosurePolicy.liveTurnScope(sessionKey: "", startedAt: t1))
        #expect(noSessionNil == noSessionEmpty)

        let scopeA1 = try #require(StepsTraceDisclosurePolicy.liveTurnScope(sessionKey: "ws#s1", startedAt: t1))
        let scopeA2 = try #require(StepsTraceDisclosurePolicy.liveTurnScope(sessionKey: "ws#s1", startedAt: t1LaterSameSecond))
        let scopeB1 = try #require(StepsTraceDisclosurePolicy.liveTurnScope(sessionKey: "ws#s2", startedAt: t1))
        #expect(scopeA1 != scopeA2)
        #expect(scopeA1 != scopeB1)
        #expect(scopeA1 != noSessionNil)

        let store = ChatRowUIStateStore()
        let collapsedKey1 = ChatRowUIStateStore.key(scope: scopeA1, part: "streamingToolsCollapsed")
        let showAllTasksKey1 = ChatRowUIStateStore.key(scope: scopeA1, part: "streamingShowAllTasks")
        let collapsedKey2 = ChatRowUIStateStore.key(scope: scopeA2, part: "streamingToolsCollapsed")
        let showAllTasksKey2 = ChatRowUIStateStore.key(scope: scopeA2, part: "streamingShowAllTasks")

        #expect(store.isOn(collapsedKey1) == false)
        #expect(store.isOn(showAllTasksKey1) == false)

        store.set(collapsedKey1, true)
        store.set(showAllTasksKey1, true)
        #expect(store.isOn(collapsedKey1) == true)
        #expect(store.isOn(showAllTasksKey1) == true)

        // Next turn (even within the same second) starts fresh
        #expect(store.isOn(collapsedKey2) == false)
        #expect(store.isOn(showAllTasksKey2) == false)
    }
}
