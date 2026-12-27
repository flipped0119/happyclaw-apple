import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

@Suite("HCWorkflowProjection · Boundary, Safety & Merge Edge Cases")
struct HCWorkflowProjectionBoundaryTests {
    @Test("Telemetry aggregation saturates safely without trapping on Int.max token or tool counts")
    func saturatingTelemetryAggregation() {
        let run = WorkflowRunSnapshot(
            taskId: "wf-overflow",
            workflowName: "overflow-guard",
            summary: "Boundary telemetry",
            status: "completed",
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "a1", state: "done", tokens: Int.max, toolCalls: Int.max),
                WorkflowAgentSnapshot(index: 1, label: "a2", state: "done", tokens: 42, toolCalls: 7),
            ]
        )
        let model = HCWorkflowProjection.project(run)
        #expect(model.totalToolCalls == Int.max)
        #expect(model.totalTokensLabel != nil)
    }

    @Test("Malformed agent with index == Int.max and blank label/id does not overflow fallback label")
    func malformedMaxIndexAgentFallbackLabel() {
        let run = WorkflowRunSnapshot(
            taskId: "wf-max-idx",
            workflowName: "malformed-index",
            summary: "Malformed index",
            status: "running",
            agents: [
                WorkflowAgentSnapshot(index: Int.max, label: "   ", agentId: nil, state: "running"),
                WorkflowAgentSnapshot(index: -5, label: "", agentId: nil, state: "queued"),
            ]
        )
        let model = HCWorkflowProjection.project(run)
        let rows = model.phases.flatMap(\.agents)
        #expect(rows.count == 2)
        #expect(rows[0].label == "Agent 1")
        #expect(rows[1].label == "Agent 2")
    }

    @Test("Aggregate-only snapshots without individual agents keep progressText and fraction consistent")
    func aggregateOnlySnapshotProgressConsistency() {
        let completed = HCWorkflowProjection.project(
            WorkflowRunSnapshot(taskId: "wf-agg-done", summary: "Done", status: "completed", agentCount: 3, agents: [])
        )
        #expect(completed.progressText == "3/3")
        #expect(completed.progressFraction == 1.0)

        let running = HCWorkflowProjection.project(
            WorkflowRunSnapshot(taskId: "wf-agg-run", summary: "Running", status: "running", agentCount: 3, agents: [])
        )
        #expect(running.progressText == "0/3+")
        #expect(running.progressFraction == 0.0)

        let failed = HCWorkflowProjection.project(
            WorkflowRunSnapshot(taskId: "wf-agg-fail", summary: "Failed", status: "failed", agentCount: 3, agents: [])
        )
        #expect(failed.progressText == nil)
        #expect(failed.progressFraction == 0.0)
    }

    @Test("Merge matches provisional toolUseId live runs against canonical taskId settled runs without duplicating")
    func mergeMatchesProvisionalToolUseIdToCanonicalTaskId() {
        let liveProvisional = WorkflowRunSnapshot(
            taskId: "toolu_wf_99",
            runId: nil,
            workflowName: "audit",
            summary: "Scanning",
            status: "running",
            startTime: 1_760_000_000_000,
            toolUseId: "toolu_wf_99",
            phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan", detail: "Pass 1")],
            agents: [
                WorkflowAgentSnapshot(
                    index: 0, label: "worker", agentId: nil, model: "opus",
                    fallbackModel: "sonnet", state: "running", attempt: 2, promptPreview: "Audit files"
                ),
            ]
        )
        let settledCanonical = WorkflowRunSnapshot(
            taskId: "wf-canonical-99",
            runId: "run-99",
            workflowName: "audit",
            summary: "Finished",
            status: "completed",
            completedAt: 1_760_000_010_000,
            durationMs: 10_000,
            toolUseId: "toolu_wf_99",
            agents: [
                WorkflowAgentSnapshot(
                    index: 0, label: "worker", agentId: "ag-canonical-1",
                    model: "opus", state: "done", resultPreview: "Clean"
                ),
            ]
        )

        let merged = HCWorkflowProjection.merge(live: [liveProvisional], settled: [settledCanonical])
        #expect(merged.count == 1)
        #expect(merged[0].taskId == "wf-canonical-99")
        #expect(merged[0].runId == "run-99")
        #expect(merged[0].toolUseId == "toolu_wf_99")
        #expect(merged[0].status == "completed")
        #expect(merged[0].phases.first?.detail == "Pass 1")
        // Optional agentId reconciliation avoids duplicating the agent when ID appears on settled side
        #expect(merged[0].agents.count == 1)
        #expect(merged[0].agents[0].agentId == "ag-canonical-1")
        #expect(merged[0].agents[0].fallbackModel == "sonnet")
        #expect(merged[0].agents[0].attempt == 2)
        #expect(merged[0].agents[0].promptPreview == "Audit files")
        #expect(merged[0].agents[0].resultPreview == "Clean")

        // Also test reverse direction: live has agentId, settled omits agentId
        let liveWithId = WorkflowRunSnapshot(
            taskId: "wf-rev",
            summary: "Live",
            status: "running",
            agents: [WorkflowAgentSnapshot(index: 0, label: "scanner", agentId: "ag-live", state: "running", promptPreview: "Scan")]
        )
        let settledWithoutId = WorkflowRunSnapshot(
            taskId: "wf-rev",
            summary: "Settled",
            status: "completed",
            agents: [WorkflowAgentSnapshot(index: 0, label: "scanner", agentId: nil, state: "done", resultPreview: "OK")]
        )
        let revMerged = HCWorkflowProjection.merge(live: [liveWithId], settled: [settledWithoutId])
        #expect(revMerged.count == 1)
        #expect(revMerged[0].agents.count == 1)
        #expect(revMerged[0].agents[0].agentId == "ag-live")
        #expect(revMerged[0].agents[0].state == "done")
        #expect(revMerged[0].agents[0].promptPreview == "Scan")
        #expect(revMerged[0].agents[0].resultPreview == "OK")
    }

    @Test("Merge compares mixed epoch-second and epoch-millisecond timestamps in consistent units")
    func mergeComparesMixedUnitTimestamps() {
        let earlierMs: TimeInterval = 1_760_000_000_000
        let laterSec: TimeInterval = 1_760_000_050

        let live = WorkflowRunSnapshot(
            taskId: "wf-ts",
            summary: "Live",
            status: "running",
            startTime: earlierMs,
            agents: [WorkflowAgentSnapshot(index: 0, label: "a", agentId: "ag-1", state: "running", startedAt: earlierMs)]
        )
        let settled = WorkflowRunSnapshot(
            taskId: "wf-ts",
            summary: "Settled",
            status: "completed",
            startTime: laterSec,
            completedAt: laterSec + 20,
            agents: [WorkflowAgentSnapshot(index: 0, label: "a", agentId: "ag-1", state: "done", startedAt: laterSec)]
        )

        let merged = HCWorkflowProjection.merge(live: [live], settled: [settled])
        #expect(merged.first?.startTime == earlierMs)
        #expect(merged.first?.agents.first?.startedAt == earlierMs)
        let projected = HCWorkflowProjection.project(merged[0])
        #expect(projected.durationLabel == "1m 10s")
    }

    @Test("Backgrounded status projects as running, duplicate generated IDs never collide, and failed merge settles live agents as failed")
    func backgroundedCollisionAndAuthoritativeFailureMerge() {
        #expect(HCWorkflowOutcome.normalize("backgrounded") == .running)

        let collidingRun = WorkflowRunSnapshot(
            taskId: "wf-dup-ids",
            summary: "Duplicate IDs",
            status: "running",
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "a", agentId: "a", state: "running"),
                WorkflowAgentSnapshot(index: 1, label: "a", agentId: "a", state: "running"),
                WorkflowAgentSnapshot(index: 2, label: "a#1", agentId: "a#1", state: "running"),
            ]
        )
        let ids = HCWorkflowProjection.project(collidingRun).phases.flatMap(\.agents).map(\.id)
        #expect(Set(ids).count == 3)

        let live = WorkflowRunSnapshot(
            taskId: "wf-fail-settle",
            summary: "Running",
            status: "running",
            agents: [WorkflowAgentSnapshot(index: 0, label: "w1", agentId: "ag-1", state: "running")]
        )
        let settledFailed = WorkflowRunSnapshot(
            taskId: "wf-fail-settle",
            summary: "Failed",
            status: "failed",
            agents: []
        )
        let merged = HCWorkflowProjection.merge(live: [live], settled: [settledFailed])
        #expect(merged.first?.status == "failed")
        #expect(merged.first?.agents.first?.state == "failed")
    }

    @Test("Core merge isolates conflicting runId executions and preserves omitted agent index from sparse JSON")
    func distinctRunIsolationAndSparseIndexPreservation() throws {
        let oldFailed = WorkflowRunSnapshot(
            taskId: "wf-retry",
            runId: "exec-1",
            workflowName: "audit",
            summary: "Old failure",
            status: "failed",
            startTime: 1_760_000_000_000,
            completedAt: 1_760_000_010_000,
            error: "Old boom",
            agents: [WorkflowAgentSnapshot(index: 0, label: "old", state: "failed")]
        )
        let freshRunning = WorkflowRunSnapshot(
            taskId: "wf-retry",
            runId: "exec-2",
            workflowName: "audit",
            summary: "Fresh attempt",
            status: "running",
            startTime: 1_760_000_050_000,
            agents: []
        )
        let merged = HCWorkflowProjection.merge(live: [freshRunning], settled: [oldFailed])
        #expect(merged.count == 1)
        #expect(merged[0].runId == "exec-2")
        #expect(merged[0].status == "running")
        #expect(merged[0].error == nil)
        #expect(merged[0].completedAt == nil)
        #expect(merged[0].agents.isEmpty)

        // Sparse terminal JSON omitting "index" preserves live index 3 even after encode/decode round-trip
        let sparseSettled = try JSONDecoder().decode(
            WorkflowRunSnapshot.self,
            from: Data(#"""
            {
              "taskId": "wf-sparse-idx",
              "summary": "Done",
              "status": "completed",
              "agents": [{ "agentId": "ag-3", "state": "done", "resultPreview": "ok" }]
            }
            """#.utf8)
        )
        let roundTrippedSparse = try JSONDecoder().decode(
            WorkflowRunSnapshot.self,
            from: try JSONEncoder().encode(sparseSettled)
        )
        let liveWithIndex = WorkflowRunSnapshot(
            taskId: "wf-sparse-idx",
            summary: "Running",
            status: "running",
            agents: [WorkflowAgentSnapshot(index: 3, label: "worker-3", agentId: "ag-3", state: "running")]
        )
        let mergedIdx = HCWorkflowProjection.merge(live: [liveWithIndex], settled: [roundTrippedSparse])
        #expect(mergedIdx.first?.agents.first?.index == 3)
        #expect(mergedIdx.first?.agents.first?.state == "done")

        // Two sparse index-omitting merges + round-trip still preserve omitted-index provenance
        let sparseA = try JSONDecoder().decode(
            WorkflowRunSnapshot.self,
            from: Data(#"{"taskId":"wf-two-sparse","summary":"S1","status":"running","agents":[{"agentId":"ag-3","state":"running"}]}"#.utf8)
        )
        let sparseB = try JSONDecoder().decode(
            WorkflowRunSnapshot.self,
            from: Data(#"{"taskId":"wf-two-sparse","summary":"S2","status":"completed","agents":[{"agentId":"ag-3","state":"done"}]}"#.utf8)
        )
        let mergedSparse = HCWorkflowProjection.merge(live: [sparseA], settled: [sparseB])
        let roundTrippedTwoSparse = try JSONDecoder().decode(
            WorkflowRunSnapshot.self,
            from: try JSONEncoder().encode(mergedSparse[0])
        )
        #expect(roundTrippedTwoSparse.agents.first?.hasExplicitIndex == false)
        let populated = WorkflowRunSnapshot(
            taskId: "wf-two-sparse",
            summary: "Populated",
            status: "running",
            agents: [WorkflowAgentSnapshot(index: 3, label: "w3", agentId: "ag-3", state: "running")]
        )
        let finalMerged = HCWorkflowProjection.merge(live: [populated], settled: [roundTrippedTwoSparse])
        #expect(finalMerged.first?.agents.first?.index == 3)
        #expect(finalMerged.first?.agents.first?.state == "done")

        // Unrecognized future status like "paused" is NOT an authoritative terminal status
        #expect(HCWorkflowProjection.hasAuthoritativeTerminalStatus("paused") == false)
        #expect(HCWorkflowProjection.hasAuthoritativeTerminalStatus("failed") == true)
        let failedRun = WorkflowRunSnapshot(taskId: "wf-p", summary: "Failed", status: "failed")
        let pausedRun = WorkflowRunSnapshot(taskId: "wf-p", summary: "Paused", status: "paused")
        let mergedPaused = HCWorkflowProjection.merge(live: [failedRun], settled: [pausedRun])
        #expect(mergedPaused.first?.status == "failed")

        // Cold persisted terminal workflow normalizes active/unknown agents to terminal outcome while preserving done agents
        let coldFailed = WorkflowRunSnapshot(
            taskId: "wf-cold-fail",
            summary: "Failed",
            status: "failed",
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "done-ag", state: "done"),
                WorkflowAgentSnapshot(index: 1, label: "unknown-ag", state: "unknown"),
                WorkflowAgentSnapshot(index: 2, label: "running-ag", state: "running"),
            ]
        )
        let coldRows = HCWorkflowProjection.project(coldFailed).phases.flatMap(\.agents)
        #expect(coldRows.map(\.state) == [.done, .failed, .failed])

        // Explicitly persisted "stalled" settles unfinished agents to .failed, while inferred inactivity stall keeps them
        let persistedStalled = WorkflowRunSnapshot(
            taskId: "wf-persisted-stalled",
            summary: "Stalled",
            status: "stalled",
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "a1", state: "done"),
                WorkflowAgentSnapshot(index: 1, label: "a2", state: "running"),
            ]
        )
        #expect(HCWorkflowProjection.project(persistedStalled).phases.flatMap(\.agents).map(\.state) == [.done, .failed])

        // Synthetic provenance (including interrupted/stopped) survives cache JSON round-trip and yields to authoritative failure
        var interruptedReducer = StreamTurnReducer()
        interruptedReducer.workflowRuns = [
            WorkflowRunSnapshot(
                taskId: "wf-cache-prov",
                summary: "Running",
                status: "running",
                agents: [
                    WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "ag-1", state: "done", completedAt: 1_200),
                    WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "running"),
                ]
            ),
        ]
        interruptedReducer.freezeForInterrupt(at: 2_000)
        let cachedRun = try JSONDecoder().decode(
            WorkflowRunSnapshot.self,
            from: try JSONEncoder().encode(interruptedReducer.workflowRuns[0])
        )
        #expect(cachedRun.isSyntheticallySettled == true)
        #expect(cachedRun.agents[0].inferredTerminalState == false)
        #expect(cachedRun.agents[1].inferredTerminalState == true)
        let authoritativeFailed = WorkflowRunSnapshot(
            taskId: "wf-cache-prov", summary: "Failed", status: "failed", completedAt: 8_000, agents: []
        )
        let mergedAfterHydration = HCWorkflowProjection.merge(live: [cachedRun], settled: [authoritativeFailed])
        #expect(mergedAfterHydration.first?.status == "failed")
        #expect(mergedAfterHydration.first?.agents[0].state == "done")
        #expect(mergedAfterHydration.first?.agents[0].completedAt == 1_200)
        #expect(mergedAfterHydration.first?.agents[1].state == "failed")
        #expect(mergedAfterHydration.first?.agents[1].completedAt == 8_000)

        // Core merge also replaces synthetic interruption timestamp when server sends explicit terminal agent without agent-level completedAt
        let authoritativeWithExplicitAgent = WorkflowRunSnapshot(
            taskId: "wf-cache-prov", summary: "Done", status: "completed", completedAt: 9_500,
            agents: [WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "done", completedAt: nil)]
        )
        let mergedExplicit = HCWorkflowProjection.merge(live: [cachedRun], settled: [authoritativeWithExplicitAgent])
        #expect(mergedExplicit.first?.agents.first(where: { $0.agentId == "ag-2" })?.state == "done")
        #expect(mergedExplicit.first?.agents.first(where: { $0.agentId == "ag-2" })?.completedAt == 9_500)

        // When BOTH server run and explicit agent omit completedAt, synthetic interruption timestamp is NOT inherited
        let authoritativeNoTimestamps = WorkflowRunSnapshot(
            taskId: "wf-cache-prov", summary: "Done", status: "completed", completedAt: nil,
            agents: [WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "done", completedAt: nil)]
        )
        let mergedNoTs = HCWorkflowProjection.merge(live: [cachedRun], settled: [authoritativeNoTimestamps])
        #expect(mergedNoTs.first?.completedAt == nil)
        #expect(mergedNoTs.first?.agents.first(where: { $0.agentId == "ag-2" })?.completedAt == nil)

        // Three-snapshot linking sequence: separate provisional + canonical entries collapse into 1 entry
        let settledProv = WorkflowRunSnapshot(
            taskId: "tool-link-1", workflowName: "linked-wf", summary: "Provisional", status: "running",
            phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan", detail: "Provisional detail")]
        )
        let settledCanon = WorkflowRunSnapshot(
            taskId: "task-link-1", summary: "Canonical", status: "completed", durationMs: 4_000
        )
        let liveLinking = WorkflowRunSnapshot(
            taskId: "task-link-1", summary: "Linking", status: "running", toolUseId: "tool-link-1"
        )
        let coalesced = HCWorkflowProjection.merge(live: [liveLinking], settled: [settledProv, settledCanon])
        #expect(coalesced.count == 1)
        #expect(coalesced[0].taskId == "task-link-1")
        #expect(coalesced[0].toolUseId == "tool-link-1")
        #expect(coalesced[0].status == "completed")
        #expect(coalesced[0].phases.first?.detail == "Provisional detail")

        // One-sided mergeWorkflowRuns also deduplicates standalone persisted lists
        let oneSided = HCWorkflowProjection.mergeWorkflowRuns(existing: nil, incoming: [settledProv, settledCanon, liveLinking])
        #expect(oneSided?.count == 1)
        #expect(oneSided?.first?.taskId == "task-link-1")
        #expect(oneSided?.first?.status == "completed")

        // Promotion across conflicting executions resolves taskId collision cleanly (no duplicate ForEach IDs)
        let provNew = WorkflowRunSnapshot(taskId: "tool-A", runId: "new", summary: "Prov new", status: "running", startTime: 5_000)
        let canonOld = WorkflowRunSnapshot(taskId: "task-B", runId: "old", summary: "Old B", status: "failed", startTime: 1_000)
        let linkNew = WorkflowRunSnapshot(taskId: "task-B", runId: "new", summary: "Link new", status: "completed", startTime: 5_000, toolUseId: "tool-A")
        let resolvedCollision = HCWorkflowProjection.deduplicate([provNew, canonOld, linkNew])
        #expect(resolvedCollision.count == 1)
        #expect(resolvedCollision[0].taskId == "task-B")
        #expect(resolvedCollision[0].runId == "new")
        #expect(resolvedCollision[0].status == "completed")

        // Three distinct conflicting runIds linking tool-A and task-B still collapse to 1 unique taskId,
        // and blank taskId snapshots normalize to runId/toolUseId or are excluded when completely unidentifiable
        // All 6 permutations of 3 distinct conflicting runs linked by one snapshot yield the single newest winner
        let snapLinkOld = WorkflowRunSnapshot(taskId: "task-B", runId: "C", summary: "C", status: "failed", startTime: 1_000, toolUseId: "tool-A")
        let snapCanonMid = WorkflowRunSnapshot(taskId: "task-B", runId: "B", summary: "B", status: "failed", startTime: 2_000)
        let snapProvNew = WorkflowRunSnapshot(taskId: "tool-A", runId: "A", summary: "A", status: "completed", startTime: 5_000)
        let permutations: [[WorkflowRunSnapshot]] = [
            [snapLinkOld, snapCanonMid, snapProvNew],
            [snapLinkOld, snapProvNew, snapCanonMid],
            [snapCanonMid, snapLinkOld, snapProvNew],
            [snapCanonMid, snapProvNew, snapLinkOld],
            [snapProvNew, snapLinkOld, snapCanonMid],
            [snapProvNew, snapCanonMid, snapLinkOld],
        ]
        for perm in permutations {
            let deduped = HCWorkflowProjection.deduplicate(perm)
            #expect(deduped.count == 1)
            #expect(deduped[0].runId == "A")
            #expect(deduped[0].status == "completed")
        }

        let blankNormalized = HCWorkflowProjection.deduplicate([
            WorkflowRunSnapshot(taskId: "   ", runId: "run-blank-1", summary: "B1", status: "completed"),
            WorkflowRunSnapshot(taskId: "", runId: "run-blank-2", summary: "B2", status: "completed"),
            WorkflowRunSnapshot(taskId: "  ", runId: nil, summary: "Unidentifiable", status: "completed"),
        ])
        #expect(blankNormalized.map(\.taskId) == ["run-blank-1", "run-blank-2"])

        // Merging a canonical taskId run with a blank-taskId completed snapshot preserves canonical taskId over runId fallback
        let canonRunning = WorkflowRunSnapshot(taskId: "task-B", runId: "run-C", summary: "Running", status: "running")
        let blankCompleted = WorkflowRunSnapshot(taskId: "", runId: "run-C", summary: "Done", status: "completed")
        let preservedCanon = HCWorkflowProjection.merge(live: [canonRunning], settled: [blankCompleted])
        #expect(preservedCanon.count == 1)
        #expect(preservedCanon[0].taskId == "task-B")
        #expect(preservedCanon[0].status == "completed")

        // Identified execution B@6000 merged with a runId-less record@2000 preserves B's authoritative startTime=6000,
        // so a subsequent delayed distinct C@4000 cannot supersede B in pickDistinctExecution.
        let identifiedB = WorkflowRunSnapshot(taskId: "task-ord", runId: "exec-B", summary: "B newest", status: "running", startTime: 6_000)
        let unattributedLink = WorkflowRunSnapshot(taskId: "task-ord", runId: nil, summary: "Unattributed", status: "running", startTime: 2_000)
        let delayedC = WorkflowRunSnapshot(taskId: "task-ord", runId: "exec-C", summary: "C older", status: "failed", startTime: 4_000)
        let bMergedFirst = HCWorkflowProjection.merge(live: [identifiedB], settled: [unattributedLink])
        #expect(bMergedFirst.count == 1)
        #expect(bMergedFirst[0].startTime == 6_000)
        let bBeatsC = HCWorkflowProjection.merge(live: bMergedFirst, settled: [delayedC])
        #expect(bBeatsC.count == 1)
        #expect(bBeatsC[0].runId == "exec-B")
        #expect(bBeatsC[0].status == "running")
        let dedupedOrder = HCWorkflowProjection.deduplicate([identifiedB, unattributedLink, delayedC])
        #expect(dedupedOrder.count == 1)
        #expect(dedupedOrder[0].runId == "exec-B")

        // Trimming whitespace-padded taskId preserves isStartTimeSynthesized so live synthesized B@6000
        // loses the timestamp-less tie to settled A@5000.
        let settledA = WorkflowRunSnapshot(taskId: "task-pad", runId: "exec-A", summary: "A", status: "completed", startTime: 5_000)
        let paddedSynthB = WorkflowRunSnapshot(
            taskId: "  task-pad  ", runId: "exec-B", summary: "B synth", status: "running",
            startTime: 6_000, isStartTimeSynthesized: true
        )
        let mergedPadded = HCWorkflowProjection.merge(live: [paddedSynthB], settled: [settledA])
        #expect(mergedPadded.count == 1)
        #expect(mergedPadded[0].runId == "exec-A")
        #expect(mergedPadded[0].status == "completed")

        // Core equivalent of Case 4b across all 6 permutations (both when B has synthesized 6000 AND when B
        // already has authoritative 2000): failed link belonging to B's toolUseId must be attributed to B and
        // never leak its failure onto winning canonical A@5000.
        let canonA5000 = WorkflowRunSnapshot(taskId: "wf-c4b", runId: "exec-A", summary: "A", status: "running", startTime: 5_000)
        let linkAt2000 = WorkflowRunSnapshot(
            taskId: "wf-c4b", runId: nil, summary: "Link fail", status: "failed",
            startTime: 2_000, toolUseId: "tu-c4b"
        )
        let provVariants = [
            WorkflowRunSnapshot(taskId: "tu-c4b", runId: "exec-B", summary: "B synth", status: "running", startTime: 6_000, toolUseId: "tu-c4b", isStartTimeSynthesized: true),
            WorkflowRunSnapshot(taskId: "tu-c4b", runId: "exec-B", summary: "B auth", status: "running", startTime: 2_000, toolUseId: "tu-c4b"),
        ]
        for provB in provVariants {
            let perms: [[WorkflowRunSnapshot]] = [
                [canonA5000, provB, linkAt2000],
                [canonA5000, linkAt2000, provB],
                [provB, canonA5000, linkAt2000],
                [provB, linkAt2000, canonA5000],
                [linkAt2000, canonA5000, provB],
                [linkAt2000, provB, canonA5000],
            ]
            for perm in perms {
                let resolved = HCWorkflowProjection.deduplicate(perm)
                #expect(resolved.count == 1)
                #expect(resolved[0].runId == "exec-A")
                #expect(resolved[0].status == "running")
            }
        }

        // Reconciling a synthetically stopped workflow (carrying an inferred agent completedAt) with an
        // authoritative terminal snapshot that omits completedAt and agents must discard the synthetic timestamp.
        let synthInterrupted = WorkflowRunSnapshot(
            taskId: "wf-inf-ts", summary: "Interrupted", status: "stopped", completedAt: 2_000,
            agents: [WorkflowAgentSnapshot(index: 0, label: "w1", agentId: "ag-1", state: "stopped", completedAt: 2_000, inferredTerminalState: true)],
            isSyntheticallySettled: true
        )
        let authTerminalNoTs = WorkflowRunSnapshot(
            taskId: "wf-inf-ts", summary: "Completed", status: "completed", completedAt: nil, agents: []
        )
        let reconciledAuth = HCWorkflowProjection.merge(live: [synthInterrupted], settled: [authTerminalNoTs])
        #expect(reconciledAuth.count == 1)
        #expect(reconciledAuth[0].status == "completed")
        #expect(reconciledAuth[0].completedAt == nil)
        #expect(reconciledAuth[0].agents.first?.state == "done")
        #expect(reconciledAuth[0].agents.first?.completedAt == nil)
        #expect(reconciledAuth[0].agents.first?.inferredTerminalState == false)
    }
}
