import Foundation
import Testing
import HappyClawKit
@testable import HappyClawChatUI

@Suite("WorkflowRunCardView")
struct WorkflowRunCardViewTests {
    private func makeAgent(
        index: Int,
        label: String,
        phaseIndex: Int? = nil,
        phaseTitle: String? = nil,
        agentId: String? = nil,
        model: String? = "sonnet",
        state: String = "running",
        lastToolName: String? = nil,
        lastToolSummary: String? = nil,
        resultPreview: String? = nil,
        tokens: Int? = nil,
        toolCalls: Int? = nil,
        durationMs: Int? = nil
    ) -> WorkflowAgentSnapshot {
        WorkflowAgentSnapshot(
            index: index,
            label: label,
            phaseIndex: phaseIndex,
            phaseTitle: phaseTitle,
            agentId: agentId,
            model: model,
            state: state,
            lastToolName: lastToolName,
            lastToolSummary: lastToolSummary,
            resultPreview: resultPreview,
            tokens: tokens,
            toolCalls: toolCalls,
            durationMs: durationMs
        )
    }

    private func makeRun(
        taskId: String = "wf-1",
        runId: String? = "run-abc",
        workflowName: String? = "review-changes",
        summary: String = "Review and verify changed files",
        status: String = "running",
        durationMs: Int? = 12_500,
        agentCount: Int? = nil,
        totalTokens: Int? = nil,
        totalToolCalls: Int? = nil,
        phases: [WorkflowPhaseSnapshot] = [],
        agents: [WorkflowAgentSnapshot] = []
    ) -> WorkflowRunSnapshot {
        WorkflowRunSnapshot(
            taskId: taskId,
            runId: runId,
            workflowName: workflowName,
            summary: summary,
            status: status,
            durationMs: durationMs,
            agentCount: agentCount,
            totalTokens: totalTokens,
            totalToolCalls: totalToolCalls,
            phases: phases,
            agents: agents
        )
    }

    @Test("Equatable leaf ignores closure identities and detects snapshot or override changes")
    @MainActor
    func equatableStability() {
        let runA = makeRun(
            status: "running",
            agents: [makeAgent(index: 0, label: "review:bugs", state: "running")]
        )
        let runB = makeRun(
            status: "completed",
            agents: [makeAgent(index: 0, label: "review:bugs", state: "completed")]
        )

        var toggledA = false
        var toggledB = false
        let card1 = WorkflowRunCardView(
            run: runA,
            expandedOverride: nil,
            onToggleExpanded: { toggledA = $0 },
            onOpenDetail: { _ in }
        )
        let card2 = WorkflowRunCardView(
            run: runA,
            expandedOverride: nil,
            onToggleExpanded: { toggledB = $0 },
            onOpenDetail: { _ in }
        )
        let cardOverrideChanged = WorkflowRunCardView(
            run: runA,
            expandedOverride: false,
            onToggleExpanded: { _ in },
            onOpenDetail: nil
        )
        let cardRunChanged = WorkflowRunCardView(
            run: runB,
            expandedOverride: nil,
            onToggleExpanded: { _ in },
            onOpenDetail: nil
        )

        #expect(card1 == card2)
        #expect(card1 != cardOverrideChanged)
        #expect(card1 != cardRunChanged)
        #expect(toggledA == false)
        #expect(toggledB == false)
    }

    @Test("Default disclosure expands while running, collapses on finish, and respects manual override")
    func disclosurePolicy() {
        // Auto defaults
        #expect(WorkflowCardDisclosurePolicy.isExpanded(isRunning: true, userOverride: nil) == true)
        #expect(WorkflowCardDisclosurePolicy.isExpanded(isRunning: false, userOverride: nil) == false)

        // Manual overrides win regardless of running state
        #expect(WorkflowCardDisclosurePolicy.isExpanded(isRunning: true, userOverride: false) == false)
        #expect(WorkflowCardDisclosurePolicy.isExpanded(isRunning: false, userOverride: true) == true)

        // Toggle transitions
        #expect(WorkflowCardDisclosurePolicy.nextOverride(isRunning: true, currentOverride: nil) == false)
        #expect(WorkflowCardDisclosurePolicy.nextOverride(isRunning: true, currentOverride: false) == true)
        #expect(WorkflowCardDisclosurePolicy.nextOverride(isRunning: false, currentOverride: nil) == true)
        #expect(WorkflowCardDisclosurePolicy.nextOverride(isRunning: false, currentOverride: true) == false)
    }

    @Test("Title fallback, outcome normalization, and running vs completed count capsules")
    func titleOutcomesAndCountCapsules() {
        // Explicit workflowName takes precedence
        let runningRun = makeRun(
            workflowName: "audit-suite",
            summary: "Fallback summary",
            status: "running",
            agentCount: 5,
            agents: [
                makeAgent(index: 0, label: "a1", state: "completed"),
                makeAgent(index: 1, label: "a2", state: "running"),
                makeAgent(index: 2, label: "a3", state: "failed"),
            ]
        )
        let runningModel = WorkflowRunCardModel.make(from: runningRun)
        #expect(runningModel.title == "audit-suite")
        #expect(runningModel.outcome == .running)
        #expect(runningModel.countLabel == "1/5+")
        #expect(runningModel.tally.done == 1)
        #expect(runningModel.tally.running == 1)
        #expect(runningModel.tally.failed == 1)
        #expect(runningModel.tally.total == 5)
        #expect(abs(runningModel.tally.doneFraction - 0.2) < 0.001)
        #expect(abs(runningModel.tally.failedFraction - 0.2) < 0.001)
        #expect(abs(runningModel.tally.runningFraction - 0.2) < 0.001)

        // Blank workflowName falls back to summary
        let summaryFallback = WorkflowRunCardModel.make(
            from: makeRun(
                workflowName: "   ",
                summary: "Migrate storage layer",
                status: "completed",
                agents: [
                    makeAgent(index: 0, label: "m1", state: "done"),
                    makeAgent(index: 1, label: "m2", state: "completed"),
                ]
            )
        )
        #expect(summaryFallback.title == "Migrate storage layer")
        #expect(summaryFallback.outcome == .completed)
        #expect(summaryFallback.countLabel == "2/2")
        #expect(summaryFallback.subline == nil)

        // Both empty fall back to "Workflow"
        let defaultTitle = WorkflowRunCardModel.make(
            from: makeRun(workflowName: nil, summary: "  ", status: "stopped", agentCount: 0, agents: [])
        )
        #expect(defaultTitle.title == "Workflow")
        #expect(defaultTitle.outcome == .stopped)
        #expect(defaultTitle.countLabel == nil)

        // Failed & stalled outcomes
        let failedModel = WorkflowRunCardModel.make(from: makeRun(status: "error", agents: []))
        #expect(failedModel.outcome == .failed)
        let stalledModel = WorkflowRunCardModel.make(from: makeRun(status: "stalled", agents: []))
        #expect(stalledModel.outcome == .stalled)
    }

    @Test("Declared phases stay ordered, undeclared phases append, and compact card caps at 4 prioritized agents")
    func phaseGroupingAndCompactAgentCap() {
        let phases = [
            WorkflowPhaseSnapshot(index: 1, title: "Verify", detail: "Adversarial checks"),
            WorkflowPhaseSnapshot(index: 0, title: "Review", detail: "Dimension scan"),
        ]
        let agents = [
            makeAgent(index: 0, label: "done-0", phaseIndex: 0, state: "completed", tokens: 1_200, toolCalls: 3),
            makeAgent(index: 1, label: "done-1", phaseIndex: 0, state: "completed", tokens: 800, toolCalls: 2),
            makeAgent(index: 2, label: "run-2", phaseIndex: 0, state: "running", lastToolName: "Grep", lastToolSummary: "Scanning trace files"),
            makeAgent(index: 3, label: "done-3", phaseIndex: 0, state: "completed"),
            makeAgent(index: 4, label: "fail-4", phaseIndex: 0, state: "failed", resultPreview: "Timeout error"),
            makeAgent(index: 5, label: "run-5", phaseIndex: 0, state: "running"),
            makeAgent(index: 6, label: "done-6", phaseIndex: 0, state: "completed"),
            // Matched by title to declared phase 1
            makeAgent(index: 7, label: "verify-by-title", phaseIndex: nil, phaseTitle: "Verify", state: "completed"),
            // Undeclared extra phase
            makeAgent(index: 8, label: "synth-agent", phaseIndex: 9, phaseTitle: "Synthesize", state: "completed"),
            // No phase info at all
            makeAgent(index: 9, label: "orphan-agent", phaseIndex: nil, phaseTitle: nil, state: "stopped"),
        ]

        let model = WorkflowRunCardModel.make(
            from: makeRun(status: "running", phases: phases, agents: agents)
        )

        #expect(model.phases.map(\.title) == ["Review", "Verify", "Synthesize", "其他阶段"])
        #expect(model.totalTokens == 2_000)
        #expect(model.totalToolCalls == 5)

        let review = model.phases[0]
        #expect(review.isCurrent == true)
        #expect(review.state == .running)
        #expect(review.agents.count == 7)
        #expect(review.visibleAgents.count == 4)
        #expect(review.hiddenAgentCount == 3)
        // Running (run-2, run-5) + failed (fail-4) + newest finished (done-6), kept in original index order
        #expect(review.visibleAgents.map(\.label) == ["run-2", "fail-4", "run-5", "done-6"])
        #expect(model.subline == "当前 Review：run-2")

        let verify = model.phases[1]
        #expect(verify.agents.map(\.label) == ["verify-by-title"])
        #expect(verify.state == .completed)

        let synth = model.phases[2]
        #expect(synth.agents.map(\.label) == ["synth-agent"])
        #expect(synth.state == .completed)

        let other = model.phases[3]
        #expect(other.agents.map(\.label) == ["orphan-agent"])
        #expect(other.state == .stopped)
    }

    @Test("Detail sheet quick filters and formatters work accurately")
    func filtersAndFormatters() {
        let phases = [
            WorkflowPhaseSnapshot(index: 0, title: "Scan"),
            WorkflowPhaseSnapshot(index: 1, title: "Verify"),
        ]
        let agents = [
            makeAgent(index: 0, label: "a-done", phaseIndex: 0, state: "completed"),
            makeAgent(index: 1, label: "a-run", phaseIndex: 0, state: "running"),
            makeAgent(index: 2, label: "a-fail", phaseIndex: 1, state: "failed"),
        ]
        let model = WorkflowRunCardModel.make(
            from: makeRun(status: "running", phases: phases, agents: agents)
        )

        #expect(model.agentCount(for: .all) == 3)
        #expect(model.agentCount(for: .running) == 1)
        #expect(model.agentCount(for: .failed) == 1)
        #expect(model.agentCount(for: .completed) == 1)

        let runningPhases = model.filteredPhases(for: .running)
        #expect(runningPhases.map(\.title) == ["Scan"])
        #expect(runningPhases[0].agents.map(\.label) == ["a-run"])

        let failedPhases = model.filteredPhases(for: .failed)
        #expect(failedPhases.map(\.title) == ["Verify"])
        #expect(failedPhases[0].agents.map(\.label) == ["a-fail"])

        let completedPhases = model.filteredPhases(for: .completed)
        #expect(completedPhases.map(\.title) == ["Scan"])
        #expect(completedPhases[0].agents.map(\.label) == ["a-done"])

        #expect(WorkflowFormatters.duration(ms: nil) == nil)
        #expect(WorkflowFormatters.duration(ms: -5) == nil)
        #expect(WorkflowFormatters.duration(ms: 420) == "420ms")
        #expect(WorkflowFormatters.duration(ms: 12_500) == "12.5s")
        #expect(WorkflowFormatters.duration(ms: 120_000) == "2m")
        #expect(WorkflowFormatters.duration(ms: 135_000) == "2m 15s")
        #expect(WorkflowFormatters.duration(ms: 3_900_000) == "1h 5m")

        #expect(WorkflowFormatters.tokens(nil) == nil)
        #expect(WorkflowFormatters.tokens(0) == nil)
        #expect(WorkflowFormatters.tokens(850) == "850")
        #expect(WorkflowFormatters.tokens(1_500) == "1.5k")
        #expect(WorkflowFormatters.tokens(125_400) == "125k")
        #expect(WorkflowFormatters.tokens(1_250_000) == "1.2M")
    }

    @Test("ChatRowUIStateStore persists tri-state workflow disclosure choices by row scope")
    @MainActor
    func rowUIStatePersistence() {
        let store = ChatRowUIStateStore()
        let key = ChatRowUIStateStore.key(scope: "msg-42", part: "workflowCard:wf-1")

        #expect(store.choiceValue(key) == nil)
        #expect(WorkflowCardDisclosurePolicy.isExpanded(isRunning: true, userOverride: nil) == true)

        store.setChoiceValue(key, "closed")
        #expect(store.choiceValue(key) == "closed")
        #expect(WorkflowCardDisclosurePolicy.isExpanded(isRunning: true, userOverride: false) == false)

        store.setChoiceValue(key, "open")
        #expect(store.choiceValue(key) == "open")
        #expect(WorkflowCardDisclosurePolicy.isExpanded(isRunning: false, userOverride: true) == true)
    }
}
