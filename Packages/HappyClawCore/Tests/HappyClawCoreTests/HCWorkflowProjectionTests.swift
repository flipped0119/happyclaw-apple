import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

@Suite("HCWorkflowProjection")
struct HCWorkflowProjectionTests {

    // MARK: - Outcome & Agent State Normalization + Stalled Detection

    @Test("Run outcome normalizes all status variants and falls back safely")
    func runOutcomeNormalization() {
        #expect(HCWorkflowOutcome.normalize("running") == .running)
        #expect(HCWorkflowOutcome.normalize("  IN_PROGRESS ") == .running)
        #expect(HCWorkflowOutcome.normalize("active") == .running)
        #expect(HCWorkflowOutcome.normalize("queued") == .running)
        #expect(HCWorkflowOutcome.normalize("pending") == .running)

        #expect(HCWorkflowOutcome.normalize("completed") == .completed)
        #expect(HCWorkflowOutcome.normalize("done") == .completed)
        #expect(HCWorkflowOutcome.normalize("succeeded") == .completed)

        #expect(HCWorkflowOutcome.normalize("failed") == .failed)
        #expect(HCWorkflowOutcome.normalize("ERROR") == .failed)
        #expect(HCWorkflowOutcome.normalize("timed_out") == .failed)

        #expect(HCWorkflowOutcome.normalize("killed") == .stopped)
        #expect(HCWorkflowOutcome.normalize("cancelled") == .stopped)
        #expect(HCWorkflowOutcome.normalize("canceled") == .stopped)
        #expect(HCWorkflowOutcome.normalize("stopped") == .stopped)
        #expect(HCWorkflowOutcome.normalize("aborted") == .stopped)

        #expect(HCWorkflowOutcome.normalize("stalled") == .stalled)
        #expect(HCWorkflowOutcome.normalize("unknown") == .completed)
        #expect(HCWorkflowOutcome.normalize("") == .completed)
    }

    @Test("Agent state normalizes tolerant status strings across SDK and hub versions")
    func agentStateNormalization() {
        #expect(HCWorkflowAgentState.normalize("completed") == .done)
        #expect(HCWorkflowAgentState.normalize("done") == .done)
        #expect(HCWorkflowAgentState.normalize("succeeded") == .done)

        #expect(HCWorkflowAgentState.normalize("running") == .running)
        #expect(HCWorkflowAgentState.normalize("in_progress") == .running)
        #expect(HCWorkflowAgentState.normalize("IN-PROGRESS") == .running)

        #expect(HCWorkflowAgentState.normalize("queued") == .queued)
        #expect(HCWorkflowAgentState.normalize("pending") == .queued)

        #expect(HCWorkflowAgentState.normalize("failed") == .failed)
        #expect(HCWorkflowAgentState.normalize("error") == .failed)

        #expect(HCWorkflowAgentState.normalize("killed") == .skipped)
        #expect(HCWorkflowAgentState.normalize("cancelled") == .skipped)
        #expect(HCWorkflowAgentState.normalize("canceled") == .skipped)
        #expect(HCWorkflowAgentState.normalize("skipped") == .skipped)

        #expect(HCWorkflowAgentState.normalize("unexpected_state") == .queued)
    }

    @Test("Running workflow transitions to stalled after silent threshold and resets on recent activity")
    func stalledTimeoutDetection() {
        let run = WorkflowRunSnapshot(
            taskId: "wf-stall",
            workflowName: "deep-audit",
            summary: "Audit codebase",
            status: "running",
            phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan")],
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "a1", phaseTitle: "Scan", agentId: "ag-1", state: "done"),
                WorkflowAgentSnapshot(index: 1, label: "a2", phaseTitle: "Scan", agentId: "ag-2", state: "running"),
            ]
        )

        let extras = HCWorkflowRunExtras(startTime: 1_000, updatedAt: 1_200, stalledThresholdSeconds: 1_800)

        // 1 second before threshold -> still running
        let stillRunning = HCWorkflowProjection.project(run, extras: extras, now: 2_999)
        #expect(stillRunning.outcome == .running)
        #expect(stillRunning.isRunning == true)
        #expect(stillRunning.runningAgentCount == 1)
        #expect(stillRunning.activePhaseTitle == "Scan")

        // Exactly at threshold -> stalled, no longer running, no active phase
        let stalled = HCWorkflowProjection.project(run, extras: extras, now: 3_000)
        #expect(stalled.outcome == .stalled)
        #expect(stalled.isRunning == false)
        #expect(stalled.runningAgentCount == 0)
        #expect(stalled.activePhaseTitle == nil)
        #expect(stalled.phases.first?.isActive == false)
        #expect(stalled.phases.first?.runningCount == 0)
        #expect(stalled.progressText == "1/2")

        // Recent agent movement resets the stall clock
        let activeByAgent = HCWorkflowProjection.project(
            run,
            extras: extras,
            agentExtrasById: ["ag-2": HCWorkflowAgentExtras(startedAt: 2_500)],
            now: 3_500
        )
        #expect(activeByAgent.outcome == .running)
        #expect(activeByAgent.isRunning == true)

        // Without `now`, pure projection does not guess wall clock
        let withoutNow = HCWorkflowProjection.project(run, extras: extras, now: nil)
        #expect(withoutNow.outcome == .running)

        // Terminal runs never flip to stalled regardless of elapsed time
        let completedRun = WorkflowRunSnapshot(
            taskId: "wf-done",
            summary: "Done",
            status: "completed",
            agents: [WorkflowAgentSnapshot(index: 0, label: "a1", state: "completed")]
        )
        let completed = HCWorkflowProjection.project(completedRun, extras: extras, now: 999_999)
        #expect(completed.outcome == .completed)
    }

    // MARK: - Progress Semantics

    @Test("Progress uses done/started+ while running, done/total when ended, and isolates failed agents")
    func progressSemanticsAndFailedSeparation() {
        let agents = [
            WorkflowAgentSnapshot(index: 0, label: "a1", state: "completed"),
            WorkflowAgentSnapshot(index: 1, label: "a2", state: "done"),
            WorkflowAgentSnapshot(index: 2, label: "a3", state: "failed"),
            WorkflowAgentSnapshot(index: 3, label: "a4", state: "running"),
            WorkflowAgentSnapshot(index: 4, label: "a5", state: "queued"),
        ]

        let runningRun = WorkflowRunSnapshot(
            taskId: "wf-prog-run",
            workflowName: "review-changes",
            summary: "Review changed files",
            status: "running",
            agents: agents
        )
        let runningModel = HCWorkflowProjection.project(runningRun)
        #expect(runningModel.progressText == "2/5+")
        #expect(runningModel.progressFraction == 0.4)
        #expect(runningModel.runningAgentCount == 1)
        #expect(runningModel.failedAgentCount == 1)

        // Hub reporting larger agentCount than listed agents uses max(agentCount, listed)
        let cappedRun = WorkflowRunSnapshot(
            taskId: "wf-capped",
            summary: "Large sweep",
            status: "running",
            agentCount: 10,
            agents: agents
        )
        let cappedModel = HCWorkflowProjection.project(cappedRun)
        #expect(cappedModel.progressText == "2/10+")
        #expect(cappedModel.progressFraction == 0.2)

        // Ended run drops trailing "+" and still keeps failed out of done
        let endedRun = WorkflowRunSnapshot(
            taskId: "wf-prog-end",
            workflowName: "review-changes",
            summary: "Review changed files",
            status: "failed",
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "a1", state: "completed"),
                WorkflowAgentSnapshot(index: 1, label: "a2", state: "completed"),
                WorkflowAgentSnapshot(index: 2, label: "a3", state: "failed"),
                WorkflowAgentSnapshot(index: 3, label: "a4", state: "killed"),
            ]
        )
        let endedModel = HCWorkflowProjection.project(endedRun)
        #expect(endedModel.outcome == .failed)
        #expect(endedModel.progressText == "2/4")
        #expect(endedModel.progressFraction == 0.5)
        #expect(endedModel.runningAgentCount == 0)
        #expect(endedModel.failedAgentCount == 1)

        // Zero-agent run produces nil progressText without NaN
        let emptyRunning = HCWorkflowProjection.project(
            WorkflowRunSnapshot(taskId: "wf-empty-run", summary: "", status: "running")
        )
        #expect(emptyRunning.progressText == nil)
        #expect(emptyRunning.progressFraction == 0.0)
        #expect(emptyRunning.title == "Workflow")

        let emptyCompleted = HCWorkflowProjection.project(
            WorkflowRunSnapshot(taskId: "wf-empty-done", summary: "Quick run", status: "completed")
        )
        #expect(emptyCompleted.progressText == nil)
        #expect(emptyCompleted.progressFraction == 1.0)
        #expect(emptyCompleted.title == "Quick run")
    }

    // MARK: - Phase Grouping & Active Phase Highlighting

    @Test("Phase blocks preserve declared order, append undeclared phases, and group unphased agents last")
    func phaseBlockOrderingAndActiveHighlight() {
        let run = WorkflowRunSnapshot(
            taskId: "wf-phases",
            workflowName: "parity-audit",
            summary: "Audit across dimensions",
            status: "running",
            phases: [
                WorkflowPhaseSnapshot(index: 0, title: "Scan", detail: "Inspect changed files"),
                WorkflowPhaseSnapshot(index: 1, title: "Verify", detail: "Adversarial check"),
                WorkflowPhaseSnapshot(index: 2, title: "Synthesize", detail: "Combine verdicts"),
            ],
            agents: [
                // Declared by title
                WorkflowAgentSnapshot(index: 0, label: "scan-1", phaseTitle: "Scan", agentId: "s1", state: "done"),
                WorkflowAgentSnapshot(index: 1, label: "scan-2", phaseTitle: "Scan", agentId: "s2", state: "done"),
                // Declared by phaseIndex when phaseTitle is nil
                WorkflowAgentSnapshot(index: 2, label: "verify-1", phaseIndex: 1, phaseTitle: nil, agentId: "v1", state: "running"),
                WorkflowAgentSnapshot(index: 3, label: "verify-2", phaseIndex: 1, phaseTitle: nil, agentId: "v2", state: "queued"),
                WorkflowAgentSnapshot(index: 4, label: "verify-3", phaseTitle: "Verify", agentId: "v3", state: "failed"),
                // Undeclared phase (must appear after all declared phases)
                WorkflowAgentSnapshot(index: 5, label: "adhoc-1", phaseTitle: "Hotfix", agentId: "h1", state: "running"),
                // Unphased agent (must appear last)
                WorkflowAgentSnapshot(index: 6, label: "loose-1", phaseIndex: nil, phaseTitle: nil, agentId: "u1", state: "completed"),
            ]
        )

        let model = HCWorkflowProjection.project(run)
        #expect(model.phases.map(\.title) == ["Scan", "Verify", "Synthesize", "Hotfix", ""])
        #expect(model.phases.map(\.index) == [0, 1, 2, 3, 4])

        // Scan: completed declared phase
        let scan = model.phases[0]
        #expect(scan.detail == "Inspect changed files")
        #expect(scan.isActive == false)
        #expect(scan.outcome == .completed)
        #expect(scan.doneCount == 2)
        #expect(scan.runningCount == 0)
        #expect(scan.failedCount == 0)
        #expect(scan.queuedCount == 0)
        #expect(scan.totalCount == 2)
        #expect(scan.progressFraction == 1.0)
        #expect(scan.defaultExpanded == false)

        // Verify: active phase with running + queued + failed
        let verify = model.phases[1]
        #expect(verify.isActive == true)
        #expect(verify.outcome == .running)
        #expect(verify.doneCount == 0)
        #expect(verify.runningCount == 1)
        #expect(verify.failedCount == 1)
        #expect(verify.queuedCount == 1)
        #expect(verify.totalCount == 3)
        #expect(verify.defaultExpanded == true)

        // Synthesize: declared phase with 0 agents started yet, sits before active Hotfix -> passed/completed
        let synthesize = model.phases[2]
        #expect(synthesize.totalCount == 0)
        #expect(synthesize.isActive == false)
        #expect(synthesize.outcome == .completed)

        // Hotfix: undeclared phase running concurrently -> latest active phase wins `activePhaseTitle`
        let hotfix = model.phases[3]
        #expect(hotfix.isActive == true)
        #expect(hotfix.runningCount == 1)
        #expect(model.activePhaseTitle == "Hotfix")

        // Unphased trailing block
        let unphased = model.phases[4]
        #expect(unphased.id == HCWorkflowPhaseBlock.unphasedID)
        #expect(unphased.isUnphased == true)
        #expect(unphased.agents.map(\.id) == ["u1"])
    }

    @Test("Phase blocks omit unphased section when all agents have phases")
    func phaseBlocksOmitEmptyUnphasedSection() {
        let run = WorkflowRunSnapshot(
            taskId: "wf-no-unphased",
            summary: "Clean phases",
            status: "completed",
            phases: [WorkflowPhaseSnapshot(index: 0, title: "Build")],
            agents: [WorkflowAgentSnapshot(index: 0, label: "b1", phaseTitle: "Build", state: "completed")]
        )
        let model = HCWorkflowProjection.project(run)
        #expect(model.phases.count == 1)
        #expect(model.phases[0].title == "Build")
        #expect(model.phases[0].outcome == .completed)
        #expect(model.activePhaseTitle == nil)
    }

    // MARK: - Agent Row Projection, Subtitle Cleaning & Metadata

    @Test("Agent row prioritizes subtitle sources, cleans multiline whitespace, formats badges and metadata")
    func agentRowSubtitleCleaningAndMetadata() {
        let run = WorkflowRunSnapshot(
            taskId: "wf-rows",
            runId: "run-99",
            workflowName: "  review-pr  \n extra  ",
            summary: "Review pull request",
            status: "failed",
            totalTokens: nil,
            totalToolCalls: nil,
            agents: [
                // 1. lastToolSummary wins over lastToolName & resultPreview, multiline cleaned
                WorkflowAgentSnapshot(
                    index: 0,
                    label: "  critic-1 \n",
                    agentId: "ag-1",
                    model: "claude-opus-4-6",
                    state: "done",
                    lastToolName: "Read",
                    lastToolSummary: "  Reading\n\tSources/App.swift   line 42  ",
                    resultPreview: "Line 1\nLine 2",
                    tokens: 15_400,
                    toolCalls: 7,
                    durationMs: 4_200
                ),
                // 2. Blank lastToolSummary falls back to lastToolName
                WorkflowAgentSnapshot(
                    index: 1,
                    label: "critic-2",
                    agentId: "ag-2",
                    model: "claude-sonnet-4-6",
                    state: "failed",
                    lastToolName: "  Grep  ",
                    lastToolSummary: "   \n\t  ",
                    resultPreview: "Matched 0 files",
                    tokens: 600,
                    toolCalls: 2,
                    durationMs: nil
                ),
                // 3. Blank tool fields fall back to single-line cleaned resultPreview
                WorkflowAgentSnapshot(
                    index: 2,
                    label: "critic-3",
                    agentId: "ag-3",
                    model: nil,
                    state: "done",
                    lastToolName: nil,
                    lastToolSummary: nil,
                    resultPreview: "\n  Found 2 issues:\n  - nil crash\n  - leak  ",
                    tokens: 0,
                    toolCalls: nil,
                    durationMs: nil
                ),
            ]
        )

        let metadata = HCWorkflowRunMetadata(
            startTime: 100,
            completedAt: 165,
            error: "\n   First error line\twith details \nSecond stack line",
            toolUseId: "toolu_01ABC",
            agentExtras: [
                "ag-1": HCWorkflowAgentExtras(
                    fallbackModel: "claude-sonnet-4-6",
                    attempt: 2,
                    promptPreview: "Review crash safety"
                ),
                "ag-2": HCWorkflowAgentExtras(
                    fallbackModel: "claude-sonnet-4-6", // same as primary -> not duplicated
                    attempt: 1,
                    startedAt: 100,
                    completedAt: 105.5
                ),
                "ag-3": HCWorkflowAgentExtras(
                    fallbackModel: "claude-haiku-4-5"
                ),
            ]
        )

        let model = HCWorkflowProjection.project(run, metadata: metadata)
        #expect(model.id == "wf-rows")
        #expect(model.runId == "run-99")
        #expect(model.title == "review-pr extra")
        #expect(model.toolUseId == "toolu_01ABC")
        #expect(model.errorHeadline == "First error line with details")
        #expect(model.durationLabel == "1m 5s")
        #expect(model.totalTokensLabel == "16.0k")
        #expect(model.totalToolCalls == 9)

        let rows = model.phases.first?.agents ?? []
        #expect(rows.count == 3)

        #expect(rows[0].label == "critic-1")
        #expect(rows[0].subtitle == "Reading Sources/App.swift line 42")
        #expect(rows[0].modelBadge == "claude-opus-4-6 → claude-sonnet-4-6")
        #expect(rows[0].attempt == 2)
        #expect(rows[0].promptPreview == "Review crash safety")
        #expect(rows[0].resultPreview == "Line 1\nLine 2")
        #expect(rows[0].tokensLabel == "15.4k")
        #expect(rows[0].toolCallsCount == 7)
        #expect(rows[0].durationLabel == "4.2s")

        #expect(rows[1].subtitle == "Grep")
        #expect(rows[1].modelBadge == "claude-sonnet-4-6")
        #expect(rows[1].attempt == 1)
        #expect(rows[1].durationLabel == "5.5s")

        #expect(rows[2].subtitle == "Found 2 issues: - nil crash - leak")
        #expect(rows[2].modelBadge == "fallback: claude-haiku-4-5")
        #expect(rows[2].tokensLabel == nil)
        #expect(rows[2].toolCallsCount == 0)

        // Verify Equatable & Hashable conformance for SwiftUI leaf view diffing
        let set: Set<HCWorkflowRunCardModel> = [model]
        #expect(set.contains(model))
    }

    @Test("Duplicate agent IDs are disambiguated so leaf view identities never collide")
    func duplicateAgentIdsAreDisambiguated() {
        let run = WorkflowRunSnapshot(
            taskId: "wf-dup-ag",
            summary: "Duplicate IDs",
            status: "running",
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "worker", agentId: "same-id", state: "done"),
                WorkflowAgentSnapshot(index: 1, label: "worker", agentId: "same-id", state: "running"),
            ]
        )
        let model = HCWorkflowProjection.project(run)
        let ids = model.phases.flatMap { $0.agents.map(\.id) }
        #expect(ids.count == 2)
        #expect(Set(ids).count == 2)
    }

    // MARK: - Compact Formatters Boundaries

    @Test("Compact token and duration formatters handle all boundary values deterministically")
    func formatterBoundaries() {
        #expect(HCWorkflowProjection.formatTokenCount(-5) == "0")
        #expect(HCWorkflowProjection.formatTokenCount(0) == "0")
        #expect(HCWorkflowProjection.formatTokenCount(999) == "999")
        #expect(HCWorkflowProjection.formatTokenCount(1_000) == "1.0k")
        #expect(HCWorkflowProjection.formatTokenCount(12_400) == "12.4k")
        #expect(HCWorkflowProjection.formatTokenCount(15_400) == "15.4k")
        #expect(HCWorkflowProjection.formatTokenCount(999_949) == "999.9k")
        #expect(HCWorkflowProjection.formatTokenCount(999_950) == "1.0M")
        #expect(HCWorkflowProjection.formatTokenCount(1_000_000) == "1.0M")
        #expect(HCWorkflowProjection.formatTokenCount(1_200_000) == "1.2M")
        #expect(HCWorkflowProjection.formatTokenCount(1_250_000) == "1.3M")

        #expect(HCWorkflowProjection.formatDurationMs(-100) == "0ms")
        #expect(HCWorkflowProjection.formatDurationMs(0) == "0ms")
        #expect(HCWorkflowProjection.formatDurationMs(500) == "500ms")
        #expect(HCWorkflowProjection.formatDurationMs(999) == "999ms")
        #expect(HCWorkflowProjection.formatDurationMs(1_000) == "1.0s")
        #expect(HCWorkflowProjection.formatDurationMs(4_200) == "4.2s")
        #expect(HCWorkflowProjection.formatDurationMs(59_949) == "59.9s")
        #expect(HCWorkflowProjection.formatDurationMs(59_950) == "1m 0s")
        #expect(HCWorkflowProjection.formatDurationMs(65_000) == "1m 5s")
        #expect(HCWorkflowProjection.formatDurationMs(135_000) == "2m 15s")
        #expect(HCWorkflowProjection.formatDurationMs(3_599_499) == "59m 59s")
        #expect(HCWorkflowProjection.formatDurationMs(3_599_500) == "1h 0m")
        #expect(HCWorkflowProjection.formatDurationMs(3_665_000) == "1h 1m")
    }

    // MARK: - Live / Settled Merge Strategy

    @Test("Merge deduplicates, preserves order, prevents terminal-to-running flicker, and guards sparse overwrites")
    func mergeLiveAndSettledSnapshots() {
        let settledSparse = WorkflowRunSnapshot(
            taskId: "t1",
            runId: "r1",
            workflowName: nil,
            summary: "",
            status: "completed",
            durationMs: 12_500,
            agentCount: nil,
            totalTokens: nil,
            totalToolCalls: nil,
            phases: [],
            agents: []
        )
        let settledSecond = WorkflowRunSnapshot(
            taskId: "t2",
            runId: "r2",
            workflowName: "second-wf",
            summary: "Second workflow",
            status: "running",
            agentCount: 2,
            totalTokens: 1_000,
            totalToolCalls: 3,
            phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan", detail: "Initial scan")],
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "a1", state: "running", lastToolName: "Read", tokens: 1_000, toolCalls: 3),
            ]
        )

        let liveRicherForT1 = WorkflowRunSnapshot(
            taskId: "t1",
            runId: "r1",
            workflowName: "audit-wf",
            summary: "Full audit summary",
            status: "running", // stale stream frame must NOT flicker settled completed back to running
            durationMs: 9_000,
            agentCount: 3,
            totalTokens: 18_000,
            totalToolCalls: 14,
            phases: [
                WorkflowPhaseSnapshot(index: 0, title: "Scan", detail: "Read files"),
                WorkflowPhaseSnapshot(index: 1, title: "Verify", detail: "Check claims"),
            ],
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "scan-1", agentId: "s1", state: "done", tokens: 10_000, toolCalls: 8),
                WorkflowAgentSnapshot(index: 1, label: "verify-1", agentId: "v1", state: "done", tokens: 8_000, toolCalls: 6),
            ]
        )
        let liveTerminalForT2 = WorkflowRunSnapshot(
            taskId: "t2",
            runId: "r2",
            workflowName: nil,
            summary: "",
            status: "completed", // live terminal beats stale settled running
            durationMs: 5_000,
            agentCount: 2,
            totalTokens: 2_500,
            totalToolCalls: 6,
            phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan", detail: nil)],
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "a1", state: "completed", resultPreview: "Clean", tokens: 2_500, toolCalls: 6),
                WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "a2", state: "completed"),
            ]
        )
        let liveBrandNew = WorkflowRunSnapshot(
            taskId: "t3",
            runId: "r3",
            workflowName: "fresh-wf",
            summary: "Newly launched",
            status: "running"
        )

        let merged = HCWorkflowProjection.merge(
            live: [liveRicherForT1, liveTerminalForT2, liveBrandNew],
            settled: [settledSparse, settledSecond]
        )

        #expect(merged.map(\.taskId) == ["t1", "t2", "t3"])

        // t1 stays terminal completed while keeping live's richer metadata, phases, and agents
        let t1 = merged[0]
        #expect(t1.status == "completed")
        #expect(t1.workflowName == "audit-wf")
        #expect(t1.summary == "Full audit summary")
        #expect(t1.durationMs == 12_500)
        #expect(t1.agentCount == 3)
        #expect(t1.totalTokens == 18_000)
        #expect(t1.totalToolCalls == 14)
        #expect(t1.phases.count == 2)
        #expect(t1.agents.count == 2)

        // t2 advances to completed from live while keeping settled phase detail and agent lastToolName
        let t2 = merged[1]
        #expect(t2.status == "completed")
        #expect(t2.workflowName == "second-wf")
        #expect(t2.summary == "Second workflow")
        #expect(t2.phases.first?.detail == "Initial scan")
        #expect(t2.agents.count == 2)
        #expect(t2.agents[0].state == "completed")
        #expect(t2.agents[0].lastToolName == "Read")
        #expect(t2.agents[0].resultPreview == "Clean")
        #expect(t2.agents[0].tokens == 2_500)

        // t3 appended in order
        #expect(merged[2].workflowName == "fresh-wf")
    }

    @Test("Merge deduplicates matching runId across differing taskIds and duplicate inputs")
    func mergeDeduplicatesByRunIdAndInternalDuplicates() {
        let settled = [
            WorkflowRunSnapshot(taskId: "canonical-t1", runId: "run-shared", workflowName: "canon", summary: "Settled", status: "completed"),
            WorkflowRunSnapshot(taskId: "canonical-t1", runId: "run-shared", workflowName: nil, summary: "", status: "running", totalTokens: 5_000),
        ]
        let live = [
            WorkflowRunSnapshot(taskId: "ephemeral-t1", runId: "run-shared", workflowName: nil, summary: "", status: "running", totalTokens: 7_000),
        ]

        let merged = HCWorkflowProjection.merge(live: live, settled: settled)
        #expect(merged.count == 1)
        #expect(merged[0].taskId == "canonical-t1")
        #expect(merged[0].status == "completed")
        #expect(merged[0].totalTokens == 7_000)
    }

    // MARK: - Disclosure Policy & Spoken Summary

    @Test("Disclosure defaults expand running workflows, collapse ended ones, and honor user overrides")
    func disclosurePolicyAndSpokenSummary() {
        let running = HCWorkflowProjection.project(
            WorkflowRunSnapshot(
                taskId: "wf-disc-1",
                workflowName: "migrate-api",
                summary: "Migrate endpoints",
                status: "running",
                durationMs: 80_000,
                phases: [WorkflowPhaseSnapshot(index: 0, title: "Transform")],
                agents: [
                    WorkflowAgentSnapshot(index: 0, label: "a1", phaseTitle: "Transform", state: "done"),
                    WorkflowAgentSnapshot(index: 1, label: "a2", phaseTitle: "Transform", state: "running"),
                ]
            )
        )
        #expect(running.disclosureKey == "workflow-wf-disc-1")
        #expect(HCWorkflowProjection.defaultExpanded(for: running, userOverride: nil) == true)
        #expect(HCWorkflowProjection.defaultExpanded(for: running, userOverride: false) == false)
        #expect(HCWorkflowProjection.defaultExpanded(for: running, userOverride: true) == true)
        #expect(running.spokenSummary.contains("migrate-api"))
        #expect(running.spokenSummary.contains("运行中"))
        #expect(running.spokenSummary.contains("Transform"))
        #expect(running.spokenSummary.contains("1/2+"))
        #expect(running.spokenSummary.contains("1m 20s"))

        let failed = HCWorkflowProjection.project(
            WorkflowRunSnapshot(
                taskId: "wf-disc-2",
                workflowName: "build-check",
                summary: "Verify build",
                status: "failed",
                durationMs: 4_200,
                agents: [
                    WorkflowAgentSnapshot(index: 0, label: "a1", state: "done"),
                    WorkflowAgentSnapshot(index: 1, label: "a2", state: "failed"),
                ]
            ),
            extras: HCWorkflowRunExtras(error: "Compilation failed\nDetail trace")
        )
        #expect(failed.disclosureKey == "workflow-wf-disc-2")
        #expect(HCWorkflowProjection.defaultExpanded(for: failed, userOverride: nil) == false)
        #expect(HCWorkflowProjection.defaultExpanded(for: failed, userOverride: true) == true)
        #expect(HCWorkflowProjection.defaultExpanded(for: failed, userOverride: false) == false)
        #expect(failed.spokenSummary.contains("build-check"))
        #expect(failed.spokenSummary.contains("已失败"))
        #expect(failed.spokenSummary.contains("1/2"))
        #expect(failed.spokenSummary.contains("1 个失败"))
        #expect(failed.spokenSummary.contains("4.2s"))
        #expect(failed.spokenSummary.contains("Compilation failed"))
        #expect(!failed.spokenSummary.contains("Detail trace"))
    }

    // MARK: - Snapshot Extended Fields & Merge Preservation

    @Test("Snapshot extended fields populate HCWorkflowRunCardModel automatically and respect explicit overrides")
    func snapshotExtendedFieldsAutoPopulateAndAllowOverrides() {
        let startMs: TimeInterval = 1_760_000_000_000
        let agentStartMs: TimeInterval = startMs + 1_500
        let agentDoneMs: TimeInterval = startMs + 6_700
        let completedMs: TimeInterval = startMs + 12_500

        let run = WorkflowRunSnapshot(
            taskId: "wf-ext-1",
            runId: "run-ext",
            workflowName: "stage2-check",
            summary: "Verify extended snapshot fields",
            status: "failed",
            startTime: startMs,
            completedAt: completedMs,
            durationMs: nil,
            error: "  Rate limit exceeded\nSecond line details  ",
            toolUseId: "toolu_wf_ext",
            phases: [WorkflowPhaseSnapshot(index: 0, title: "Audit")],
            agents: [
                WorkflowAgentSnapshot(
                    index: 0,
                    label: "auditor",
                    phaseTitle: "Audit",
                    agentId: "ag-ext-1",
                    model: "claude-opus-4-6",
                    fallbackModel: "claude-sonnet-4-6",
                    state: "failed",
                    queuedAt: startMs + 500,
                    startedAt: agentStartMs,
                    completedAt: agentDoneMs,
                    attempt: 2,
                    lastToolName: "Bash",
                    lastToolSummary: "Running lint checks",
                    promptPreview: "Inspect changed files for regressions",
                    resultPreview: "Exit code 1",
                    tokens: 2_400,
                    toolCalls: 4,
                    durationMs: nil
                ),
            ]
        )

        let projected = HCWorkflowProjection.project(run)
        #expect(projected.errorHeadline == "Rate limit exceeded")
        #expect(projected.toolUseId == "toolu_wf_ext")
        #expect(projected.durationLabel == "12.5s")
        let row = projected.phases.first?.agents.first
        #expect(row?.modelBadge == "claude-opus-4-6 → claude-sonnet-4-6")
        #expect(row?.attempt == 2)
        #expect(row?.promptPreview == "Inspect changed files for regressions")
        #expect(row?.lastToolName == "Bash")
        #expect(row?.lastToolSummary == "Running lint checks")
        #expect(row?.durationLabel == "5.2s")

        // Caller overrides take precedence over snapshot values
        let overridden = HCWorkflowProjection.project(
            run,
            extras: HCWorkflowRunExtras(error: "Override error", toolUseId: "toolu_override"),
            agentExtrasById: [
                "ag-ext-1": HCWorkflowAgentExtras(
                    fallbackModel: "claude-haiku-4-5",
                    attempt: 3,
                    promptPreview: "Override prompt"
                ),
            ]
        )
        #expect(overridden.errorHeadline == "Override error")
        #expect(overridden.toolUseId == "toolu_override")
        let overriddenRow = overridden.phases.first?.agents.first
        #expect(overriddenRow?.modelBadge == "claude-opus-4-6 → claude-haiku-4-5")
        #expect(overriddenRow?.attempt == 3)
        #expect(overriddenRow?.promptPreview == "Override prompt")
    }

    @Test("Snapshot ms timestamps drive stalled detection and survive live+settled merge")
    func snapshotTimestampsStallAndMergePreservation() {
        let startMs: TimeInterval = 1_760_000_000_000
        let running = WorkflowRunSnapshot(
            taskId: "wf-stall-ms",
            runId: "run-stall-ms",
            workflowName: "long-audit",
            summary: "Scanning repo",
            status: "running",
            startTime: startMs,
            error: nil,
            toolUseId: "toolu_live",
            agents: [
                WorkflowAgentSnapshot(
                    index: 0,
                    label: "worker-1",
                    agentId: "ag-1",
                    model: "opus",
                    fallbackModel: "sonnet",
                    state: "running",
                    queuedAt: startMs + 10_000,
                    startedAt: startMs + 20_000,
                    attempt: 2,
                    promptPreview: "Check concurrency"
                ),
            ]
        )

        // 1,799s after last activity (startedAt = startSec + 20) -> still running
        let startSec = startMs / 1_000.0
        #expect(HCWorkflowProjection.project(running, now: startSec + 20 + 1_799).outcome == .running)
        // 1,800s after last activity -> stalled
        #expect(HCWorkflowProjection.project(running, now: startSec + 20 + 1_800).outcome == .stalled)

        // Merging live (rich metadata, running) with settled (terminal, sparse) preserves both
        let settled = WorkflowRunSnapshot(
            taskId: "wf-stall-ms",
            runId: "run-stall-ms",
            workflowName: "long-audit",
            summary: "Completed",
            status: "completed",
            completedAt: startMs + 90_000,
            durationMs: 90_000,
            agents: [
                WorkflowAgentSnapshot(
                    index: 0,
                    label: "worker-1",
                    agentId: "ag-1",
                    model: "opus",
                    state: "done",
                    completedAt: startMs + 85_000,
                    resultPreview: "All clear"
                ),
            ]
        )
        let merged = HCWorkflowProjection.merge(live: [running], settled: [settled])
        #expect(merged.count == 1)
        #expect(merged[0].status == "completed")
        #expect(merged[0].startTime == startMs)
        #expect(merged[0].completedAt == startMs + 90_000)
        #expect(merged[0].toolUseId == "toolu_live")
        let mergedAgent = merged[0].agents.first
        #expect(mergedAgent?.state == "done")
        #expect(mergedAgent?.fallbackModel == "sonnet")
        #expect(mergedAgent?.attempt == 2)
        #expect(mergedAgent?.promptPreview == "Check concurrency")
        #expect(mergedAgent?.startedAt == startMs + 20_000)
        #expect(mergedAgent?.completedAt == startMs + 85_000)
        #expect(mergedAgent?.resultPreview == "All clear")

        // ChatMessageReconciler.mergeMessage also uses HCWorkflowProjection.merge
        let existingMsg = ChatMessage(
            id: "reply-1", chatJid: "web:home#s1", sender: "assistant", senderName: "HappyClaw",
            content: "Working", timestamp: "2026-12-28T00:00:00Z", isFromMe: true,
            workflowRuns: [running]
        )
        let incomingMsg = ChatMessage(
            id: "msg-1", chatJid: "web:home#s1", sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: "2026-12-28T00:01:30Z", isFromMe: true,
            workflowRuns: [settled]
        )
        let mergedMsg = ChatMessageReconciler.mergeMessage(incoming: incomingMsg, existing: existingMsg)
        #expect(mergedMsg.workflowRuns?.count == 1)
        #expect(mergedMsg.workflowRuns?.first?.status == "completed")
        #expect(mergedMsg.workflowRuns?.first?.toolUseId == "toolu_live")
        #expect(mergedMsg.workflowRuns?.first?.agents.first?.promptPreview == "Check concurrency")
    }
}
