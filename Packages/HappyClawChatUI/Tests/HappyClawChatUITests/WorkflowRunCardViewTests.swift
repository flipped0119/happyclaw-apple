import Foundation
import Testing
import HappyClawCore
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
        fallbackModel: String? = nil,
        state: String = "running",
        attempt: Int? = nil,
        lastToolName: String? = nil,
        lastToolSummary: String? = nil,
        promptPreview: String? = nil,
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
            fallbackModel: fallbackModel,
            state: state,
            attempt: attempt,
            lastToolName: lastToolName,
            lastToolSummary: lastToolSummary,
            promptPreview: promptPreview,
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
        error: String? = nil,
        toolUseId: String? = nil,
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
            error: error,
            toolUseId: toolUseId,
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

    @Test("Default disclosure delegates to HCWorkflowProjection, collapses on finish, and respects manual override")
    func disclosurePolicy() {
        let runningModel = HCWorkflowProjection.project(makeRun(status: "running"))
        let finishedModel = HCWorkflowProjection.project(makeRun(status: "completed"))

        // Auto defaults via HCWorkflowProjection
        #expect(WorkflowCardDisclosurePolicy.isExpanded(for: runningModel, userOverride: nil) == true)
        #expect(WorkflowCardDisclosurePolicy.isExpanded(for: finishedModel, userOverride: nil) == false)

        // Manual overrides win regardless of running state
        #expect(WorkflowCardDisclosurePolicy.isExpanded(for: runningModel, userOverride: false) == false)
        #expect(WorkflowCardDisclosurePolicy.isExpanded(for: finishedModel, userOverride: true) == true)

        // Toggle transitions
        #expect(WorkflowCardDisclosurePolicy.nextOverride(isRunning: true, currentOverride: nil) == false)
        #expect(WorkflowCardDisclosurePolicy.nextOverride(isRunning: true, currentOverride: false) == true)
        #expect(WorkflowCardDisclosurePolicy.nextOverride(isRunning: false, currentOverride: nil) == true)
        #expect(WorkflowCardDisclosurePolicy.nextOverride(isRunning: false, currentOverride: true) == false)
    }

    @Test("HCWorkflowProjection powers titles, outcomes, error headlines, model badges, attempts, and prompt previews")
    func projectionFieldsAndBadges() {
        let runningRun = makeRun(
            workflowName: "audit-suite",
            summary: "Fallback summary",
            status: "running",
            agentCount: 5,
            agents: [
                makeAgent(index: 0, label: "a1", state: "completed"),
                makeAgent(
                    index: 1,
                    label: "a2",
                    model: "opus",
                    fallbackModel: "sonnet",
                    state: "running",
                    attempt: 2,
                    lastToolName: "Grep",
                    lastToolSummary: "Scanning sources",
                    promptPreview: "Audit concurrency safety"
                ),
                makeAgent(index: 2, label: "a3", state: "failed"),
            ]
        )
        let runningPres = WorkflowRunPresentation.make(from: runningRun)
        #expect(runningPres.model.title == "audit-suite")
        #expect(runningPres.model.outcome == .running)
        #expect(runningPres.model.progressText == "1/5+")
        #expect(runningPres.tally.done == 1)
        #expect(runningPres.tally.running == 1)
        #expect(runningPres.tally.failed == 1)
        #expect(runningPres.tally.total == 5)
        #expect(abs(runningPres.tally.doneFraction - 0.2) < 0.001)
        #expect(abs(runningPres.tally.failedFraction - 0.2) < 0.001)
        #expect(abs(runningPres.tally.runningFraction - 0.2) < 0.001)

        let activeAgent = runningPres.allAgents[1]
        #expect(activeAgent.modelBadge == "opus → sonnet")
        #expect(activeAgent.attempt == 2)
        #expect(activeAgent.promptPreview == "Audit concurrency safety")
        #expect(activeAgent.lastToolName == "Grep")
        #expect(activeAgent.lastToolSummary == "Scanning sources")

        // Failed run surfaces errorHeadline as subline and spokenSummary
        let failedPres = WorkflowRunPresentation.make(
            from: makeRun(
                workflowName: "deploy-check",
                summary: "Run deployment verification",
                status: "error",
                error: "Signing certificate expired\nFull stack trace",
                agents: []
            )
        )
        #expect(failedPres.model.outcome == .failed)
        #expect(failedPres.model.errorHeadline == "Signing certificate expired")
        #expect(failedPres.subline == "Signing certificate expired")
        #expect(failedPres.model.spokenSummary.contains("Signing certificate expired"))

        // Blank workflowName falls back to summary; both empty fall back to "Workflow"
        let summaryFallback = WorkflowRunPresentation.make(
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
        #expect(summaryFallback.model.title == "Migrate storage layer")
        #expect(summaryFallback.model.outcome == .completed)
        #expect(summaryFallback.model.progressText == "2/2")
        #expect(summaryFallback.subline == nil)

        let defaultTitle = WorkflowRunPresentation.make(
            from: makeRun(workflowName: nil, summary: "  ", status: "stopped", agentCount: 0, agents: [])
        )
        #expect(defaultTitle.model.title == "Workflow")
        #expect(defaultTitle.model.outcome == .stopped)
        #expect(defaultTitle.model.progressText == nil)

        let stalledPres = WorkflowRunPresentation.make(from: makeRun(status: "stalled", agents: []))
        #expect(stalledPres.model.outcome == .stalled)
    }

    @Test("Declared phases stay ordered, undeclared phases append, and compact card caps at 4 prioritized agents")
    func phaseGroupingAndCompactAgentCap() {
        let phases = [
            WorkflowPhaseSnapshot(index: 0, title: "Review", detail: "Dimension scan"),
            WorkflowPhaseSnapshot(index: 1, title: "Verify", detail: "Adversarial checks"),
        ]
        let agents = [
            makeAgent(index: 0, label: "done-0", phaseIndex: 0, state: "completed", tokens: 1_200, toolCalls: 3),
            makeAgent(index: 1, label: "done-1", phaseIndex: 0, state: "completed", tokens: 800, toolCalls: 2),
            makeAgent(index: 2, label: "run-2", phaseIndex: 0, state: "running", lastToolName: "Grep", lastToolSummary: "Scanning trace files"),
            makeAgent(index: 3, label: "done-3", phaseIndex: 0, state: "completed"),
            makeAgent(index: 4, label: "fail-4", phaseIndex: 0, state: "failed", resultPreview: "Timeout error"),
            makeAgent(index: 5, label: "run-5", phaseIndex: 0, state: "running"),
            makeAgent(index: 6, label: "done-6", phaseIndex: 0, state: "completed"),
            makeAgent(index: 7, label: "verify-by-title", phaseIndex: nil, phaseTitle: "Verify", state: "completed"),
            makeAgent(index: 8, label: "synth-agent", phaseIndex: 9, phaseTitle: "Synthesize", state: "completed"),
            makeAgent(index: 9, label: "orphan-agent", phaseIndex: nil, phaseTitle: nil, state: "stopped"),
        ]

        let pres = WorkflowRunPresentation.make(
            from: makeRun(status: "running", phases: phases, agents: agents)
        )

        #expect(pres.model.phases.map { pres.displayTitle(for: $0) } == ["Review", "Verify", "Synthesize", "其他阶段"])
        #expect(pres.model.totalTokensLabel == "2.0k")
        #expect(pres.model.totalToolCalls == 5)

        let review = pres.model.phases[0]
        let compact = pres.compactAgents(for: review)
        #expect(review.isActive == true)
        #expect(review.outcome == .running)
        #expect(review.agents.count == 7)
        #expect(compact.visible.count == 4)
        #expect(compact.hiddenCount == 3)
        #expect(compact.visible.map(\.label) == ["run-2", "fail-4", "run-5", "done-6"])
        #expect(pres.subline == "当前 Review：run-2")

        let verify = pres.model.phases[1]
        #expect(verify.agents.map(\.label) == ["verify-by-title"])
        #expect(verify.outcome == .completed)

        let synth = pres.model.phases[2]
        #expect(synth.agents.map(\.label) == ["synth-agent"])
        #expect(synth.outcome == .completed)

        let other = pres.model.phases[3]
        #expect(other.agents.map(\.label) == ["orphan-agent"])
        #expect(other.outcome == .stopped)
    }

    @Test("Detail sheet quick filters work accurately against HCWorkflowAgentState")
    func quickFilters() {
        let phases = [
            WorkflowPhaseSnapshot(index: 0, title: "Scan"),
            WorkflowPhaseSnapshot(index: 1, title: "Verify"),
        ]
        let agents = [
            makeAgent(index: 0, label: "a-done", phaseIndex: 0, state: "completed"),
            makeAgent(index: 1, label: "a-run", phaseIndex: 0, state: "running"),
            makeAgent(index: 2, label: "a-fail", phaseIndex: 1, state: "failed"),
        ]
        let pres = WorkflowRunPresentation.make(
            from: makeRun(status: "running", phases: phases, agents: agents)
        )

        #expect(pres.agentCount(for: .all) == 3)
        #expect(pres.agentCount(for: .running) == 1)
        #expect(pres.agentCount(for: .failed) == 1)
        #expect(pres.agentCount(for: .completed) == 1)

        let runningPhases = pres.filteredPhases(for: .running)
        #expect(runningPhases.map(\.title) == ["Scan"])
        #expect(runningPhases[0].agents.map(\.label) == ["a-run"])

        let failedPhases = pres.filteredPhases(for: .failed)
        #expect(failedPhases.map(\.title) == ["Verify"])
        #expect(failedPhases[0].agents.map(\.label) == ["a-fail"])

        let completedPhases = pres.filteredPhases(for: .completed)
        #expect(completedPhases.map(\.title) == ["Scan"])
        #expect(completedPhases[0].agents.map(\.label) == ["a-done"])

        // Stalled workflow keeps running filter count consistent with filteredPhases results
        let stalledPres = WorkflowRunPresentation.make(
            from: makeRun(
                status: "stalled",
                phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan")],
                agents: [makeAgent(index: 0, label: "a-stuck", phaseIndex: 0, state: "running")]
            )
        )
        #expect(stalledPres.model.outcome == .stalled)
        #expect(stalledPres.agentCount(for: .running) == stalledPres.filteredPhases(for: .running).flatMap(\.agents).count)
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
