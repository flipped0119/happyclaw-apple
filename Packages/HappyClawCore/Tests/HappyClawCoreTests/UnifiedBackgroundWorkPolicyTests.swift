import Foundation
import Testing
import HappyClawKit
@testable import HappyClawCore

@Suite("UnifiedBackgroundWorkPolicy", .timeLimit(.minutes(1)))
struct UnifiedBackgroundWorkPolicyTests {
    private func makeWorkItem(
        id: String,
        title: String = "Worker Task",
        status: String = "open",
        stage: String? = "working",
        origin: String? = "delegated",
        originAgentId: String? = "main",
        seq: Int = 1,
        updatedAt: String? = "2026-12-26T00:10:00Z",
        endedAt: String? = nil,
        attention: String? = nil,
        summary: String? = nil
    ) -> WorkItem {
        WorkItem(
            id: id,
            title: title,
            status: status,
            summary: summary,
            updatedAt: updatedAt,
            workspaceJid: "web:home",
            agentId: "worker-\(id)",
            stage: stage,
            attention: attention,
            origin: origin,
            originAgentId: originAgentId,
            endedAt: endedAt,
            seq: seq
        )
    }

    private func makeSdkTask(
        id: String,
        taskType: String = "local_bash",
        title: String = "swift test",
        status: SessionBackgroundTaskStatus = .running,
        startedAt: Int64 = 1_000,
        updatedAt: Int64 = 2_000,
        endedAt: Int64? = nil,
        summary: String? = nil,
        lastToolName: String? = nil
    ) -> SessionBackgroundTask {
        SessionBackgroundTask(
            id: id,
            taskType: taskType,
            title: title,
            command: taskType == "local_bash" ? "swift test" : nil,
            status: status,
            startedAt: startedAt,
            updatedAt: updatedAt,
            endedAt: endedAt,
            summary: summary,
            hasOutputFile: true,
            lastToolName: lastToolName
        )
    }

    @Test("merges delegated work items and SDK tasks with strict urgency priority 0..3")
    func mergeAndPriorityOrdering() {
        let attentionWork = makeWorkItem(id: "w-attn", stage: "approval", seq: 3, attention: "请确认发布")
        let failedWork = makeWorkItem(id: "w-fail", stage: "failed", seq: 2)
        let runningWork2 = makeWorkItem(id: "w-run-2", stage: "working", seq: 4)
        let runningWork1 = makeWorkItem(id: "w-run-1", stage: "working", seq: 1)
        let endedWork = makeWorkItem(
            id: "w-done",
            status: "ended",
            stage: "ready",
            seq: 5,
            endedAt: "2026-12-26T00:15:00Z"
        )
        let otherSessionWork = makeWorkItem(id: "w-other", originAgentId: "other-session")

        let failedSdk = makeSdkTask(id: "s-fail", status: .failed, startedAt: 100, updatedAt: 500, endedAt: 500)
        let runningSdkEarly = makeSdkTask(id: "s-run-1", status: .running, startedAt: 200, updatedAt: 300)
        let runningSdkLate = makeSdkTask(id: "s-run-2", status: .running, startedAt: 400, updatedAt: 450)
        let completedSdk = makeSdkTask(id: "s-done", status: .completed, startedAt: 50, updatedAt: 600, endedAt: 600)
        let stoppedSdk = makeSdkTask(id: "s-stop", status: .stopped, startedAt: 60, updatedAt: 700, endedAt: 700)

        let dock = UnifiedBackgroundWorkPolicy.selectDockItems(
            workItems: [endedWork, runningWork2, failedWork, attentionWork, runningWork1, otherSessionWork],
            sdkTasks: [stoppedSdk, completedSdk, runningSdkLate, failedSdk, runningSdkEarly],
            sessionId: "main",
            personWroteAtMs: nil,
            includeDelegated: true
        )

        // Dock excludes completed/stopped SDK tasks and other sessions' work items
        let keys = dock.map(\.key)
        #expect(!keys.contains("sdk:s-done"))
        #expect(!keys.contains("sdk:s-stop"))
        #expect(!keys.contains("work:w-other"))

        // Priority 0 (attention) first, then priority 1 (failed), then priority 2 (running), then priority 3 (ended)
        #expect(dock.first?.key == "work:w-attn")
        #expect(dock.first?.status == .attention)
        #expect(dock.first?.priority == 0)

        let priorities = dock.map(\.priority)
        #expect(priorities == priorities.sorted())

        // Delegated running items preserve seq ascending
        let runningDelegated = dock.filter { $0.kind == .delegated && $0.status == .running }
        #expect(runningDelegated.map(\.key) == ["work:w-run-1", "work:w-run-2"])

        // Running SDK tasks preserve startedAt ascending
        let runningSdk = dock.filter { $0.kind == .sdk && $0.status == .running }
        #expect(runningSdk.map(\.key) == ["sdk:s-run-1", "sdk:s-run-2"])

        #expect(dock.last?.key == "work:w-done")
    }

    @Test("hides ended delegated items and failed SDK tasks after person writes a newer message")
    func personWroteAtCutoff() {
        let cutoffDate = WorkItemPolicy.parseTimestamp("2026-12-26T00:20:00Z")!
        let cutoffMs = Int64(cutoffDate.timeIntervalSince1970 * 1000)

        let oldEndedWork = makeWorkItem(id: "w-old", status: "ended", stage: "ready", endedAt: "2026-12-26T00:19:59Z")
        let newEndedWork = makeWorkItem(id: "w-new", status: "ended", stage: "ready", endedAt: "2026-12-26T00:20:01Z")
        let openWork = makeWorkItem(id: "w-open", status: "open", stage: "working")

        let oldFailedSdk = makeSdkTask(id: "s-old-fail", status: .failed, startedAt: cutoffMs - 5000, updatedAt: cutoffMs - 1000, endedAt: cutoffMs - 1000)
        let newFailedSdk = makeSdkTask(id: "s-new-fail", status: .failed, startedAt: cutoffMs - 5000, updatedAt: cutoffMs + 1000, endedAt: cutoffMs + 1000)
        let runningSdk = makeSdkTask(id: "s-run", status: .running, startedAt: cutoffMs - 9000, updatedAt: cutoffMs - 8000)

        let dock = UnifiedBackgroundWorkPolicy.selectDockItems(
            workItems: [oldEndedWork, newEndedWork, openWork],
            sdkTasks: [oldFailedSdk, newFailedSdk, runningSdk],
            sessionId: "main",
            personWroteAtMs: cutoffMs,
            includeDelegated: true
        )
        let keys = Set(dock.map(\.key))
        #expect(keys == ["work:w-open", "work:w-new", "sdk:s-run", "sdk:s-new-fail"])
    }

    @Test("selectPanelSections includes all ended SDK tasks and partitions attention/running/ended")
    func panelSectionsPartitioning() {
        let openFailedWork = makeWorkItem(id: "w-open-fail", status: "open", stage: "failed")
        let blockedWork = makeWorkItem(id: "w-blocked", status: "open", stage: "blocked")
        #expect(UnifiedBackgroundWorkPolicy.isBlockedWaitingInput(blockedWork))
        #expect(UnifiedBackgroundWorkPolicy.makeUnifiedItem(from: blockedWork).statusLabel == "等待输入（不占并发名额）")
        let endedBlocked = makeWorkItem(id: "ended", status: "ended", stage: "blocked")
        #expect(!UnifiedBackgroundWorkPolicy.isBlockedWaitingInput(endedBlocked))
        #expect(UnifiedBackgroundWorkPolicy.makeUnifiedItem(from: endedBlocked).statusLabel != UnifiedBackgroundWorkPolicy.blockedConcurrencyLabel)
        let runningWork = makeWorkItem(id: "w-run", status: "open", stage: "working")
        let completedSdk = makeSdkTask(id: "s-done", status: .completed, startedAt: 100, updatedAt: 300, endedAt: 300)
        let stoppedSdk = makeSdkTask(id: "s-stop", status: .stopped, startedAt: 100, updatedAt: 500, endedAt: 500)
        let runningSdk = makeSdkTask(id: "s-run", status: .running, startedAt: 200, updatedAt: 250)

        let sections = UnifiedBackgroundWorkPolicy.selectPanelSections(
            workItems: [openFailedWork, blockedWork, runningWork],
            sdkTasks: [completedSdk, stoppedSdk, runningSdk],
            sessionId: "main",
            includeDelegated: true
        )
        #expect(sections.attention.map(\.key) == ["work:w-blocked", "work:w-open-fail"])
        #expect(sections.running.count == 2)
        // Ended sorts newest first
        #expect(sections.ended.map(\.key) == ["sdk:s-stop", "sdk:s-done"])
        #expect(sections.all.count == 6)
        #expect(sections.summary == UnifiedBackgroundSummary(
            total: 6,
            attention: 1,
            running: 2,
            failed: 1,
            completed: 1,
            stopped: 1
        ))
        #expect(sections.summary.summaryText == "1 个等你处理 · 1 个失败 · 2 个进行中")
    }

    @Test("BackgroundDockExpandState auto-expands <=2, auto-collapses >=3, preserves within-bucket toggles, resets on boundary crossings")
    func bucketExpandStateMachine() {
        // Default behavior per bucket
        #expect(BackgroundDockExpandState(count: 0).isExpanded(count: 0) == false)
        #expect(BackgroundDockExpandState(count: 1).isExpanded(count: 1) == true)
        #expect(BackgroundDockExpandState(count: 2).isExpanded(count: 2) == true)
        #expect(BackgroundDockExpandState(count: 3).isExpanded(count: 3) == false)

        // Manual collapse inside compact (<=2) persists across 2 -> 1
        var state = BackgroundDockExpandState(count: 2)
        state.toggle(count: 2)
        #expect(state.manualOverride == false)
        #expect(state.isExpanded(count: 2) == false)
        state.reconcile(count: 1)
        #expect(state.bucket == .compact)
        #expect(state.manualOverride == false)
        #expect(state.isExpanded(count: 1) == false)

        // Crossing 1 -> 3 enters .many and clears manualOverride (auto-collapsed)
        state.reconcile(count: 3)
        #expect(state.bucket == .many)
        #expect(state.manualOverride == nil)
        #expect(state.isExpanded(count: 3) == false)

        // Manual expand inside .many persists across 3 -> 4
        state.toggle(count: 3)
        #expect(state.manualOverride == true)
        #expect(state.isExpanded(count: 3) == true)
        state.reconcile(count: 4)
        #expect(state.bucket == .many)
        #expect(state.manualOverride == true)
        #expect(state.isExpanded(count: 4) == true)

        // Crossing back 4 -> 2 enters .compact and resets manualOverride (auto-expanded)
        state.reconcile(count: 2)
        #expect(state.bucket == .compact)
        #expect(state.manualOverride == nil)
        #expect(state.isExpanded(count: 2) == true)

        // Round-trip through empty (2 -> 0 -> 1) clears manual collapse override
        state.toggle(count: 2)
        #expect(state.isExpanded(count: 2) == false)
        state.reconcile(count: 0)
        #expect(state.bucket == .empty)
        #expect(state.manualOverride == nil)
        state.reconcile(count: 1)
        #expect(state.bucket == .compact)
        #expect(state.isExpanded(count: 1) == true)
    }

    @Test("summary formatting, kind labels, symbols, and elapsed time formatting")
    func labelsAndFormatting() {
        #expect(UnifiedBackgroundSummary.empty.summaryText == nil)
        #expect(UnifiedBackgroundSummary(total: 2, attention: 0, running: 0, failed: 0, completed: 1, stopped: 1).summaryText == "2 个已结束")
        #expect(UnifiedBackgroundWorkPolicy.sdkKindLabel(for: "local_bash") == "命令")
        #expect(UnifiedBackgroundWorkPolicy.sdkKindLabel(for: "monitor_ci") == "监视器")
        #expect(UnifiedBackgroundWorkPolicy.sdkKindLabel(for: "local_workflow") == "工作流")
        #expect(UnifiedBackgroundWorkPolicy.sdkKindLabel(for: "local_agent") == "子代理")
        #expect(UnifiedBackgroundWorkPolicy.sdkKindLabel(for: "custom_other") == "后台任务")

        #expect(UnifiedBackgroundWorkPolicy.sdkKindSymbolName(for: "local_bash") == "terminal")
        #expect(UnifiedBackgroundWorkPolicy.sdkKindSymbolName(for: "monitor") == "dot.radiowaves.left.and.right")
        #expect(UnifiedBackgroundWorkPolicy.sdkKindSymbolName(for: "local_workflow") == "point.3.connected.trianglepath.dotted")
        #expect(UnifiedBackgroundWorkPolicy.sdkKindSymbolName(for: "local_agent") == "cpu")

        #expect(UnifiedBackgroundWorkPolicy.formatElapsed(seconds: -5) == "0:00")
        #expect(UnifiedBackgroundWorkPolicy.formatElapsed(seconds: 65) == "1:05")
        #expect(UnifiedBackgroundWorkPolicy.formatElapsed(seconds: 3661) == "1:01:01")
    }

    @Test("sortsBefore satisfies strict weak ordering (irreflexive, antisymmetric, transitive) across mixed delegated and SDK items")
    func sortsBeforeStrictWeakOrdering() {
        let items: [UnifiedBackgroundItem] = [
            // Active (priority 2): exact counterexample where non-total comparator formed A < C < B < A cycle
            UnifiedBackgroundItem(
                key: "work:a", kind: .delegated, status: .running, priority: 2,
                title: "A", subtitle: nil, statusLabel: "工作中", startedAtMs: 500, endedAtMs: nil, seq: 1,
                workItem: nil, sdkTask: nil
            ),
            UnifiedBackgroundItem(
                key: "sdk:b", kind: .sdk, status: .running, priority: 2,
                title: "B", subtitle: nil, statusLabel: "运行中", startedAtMs: 300, endedAtMs: nil, seq: nil,
                workItem: nil, sdkTask: nil
            ),
            UnifiedBackgroundItem(
                key: "work:c", kind: .delegated, status: .running, priority: 2,
                title: "C", subtitle: nil, statusLabel: "工作中", startedAtMs: 100, endedAtMs: nil, seq: 2,
                workItem: nil, sdkTask: nil
            ),
            // Ended (priority 3) mixed timestamps
            UnifiedBackgroundItem(
                key: "work:e1", kind: .delegated, status: .completed, priority: 3,
                title: "E1", subtitle: nil, statusLabel: "已完成", startedAtMs: 100, endedAtMs: 200, seq: 1,
                workItem: nil, sdkTask: nil
            ),
            UnifiedBackgroundItem(
                key: "sdk:e2", kind: .sdk, status: .completed, priority: 3,
                title: "E2", subtitle: nil, statusLabel: "已完成", startedAtMs: 100, endedAtMs: 300, seq: nil,
                workItem: nil, sdkTask: nil
            ),
            UnifiedBackgroundItem(
                key: "work:e3", kind: .delegated, status: .stopped, priority: 3,
                title: "E3", subtitle: nil, statusLabel: "已停止", startedAtMs: 100, endedAtMs: 400, seq: 2,
                workItem: nil, sdkTask: nil
            ),
        ]

        let lt = UnifiedBackgroundWorkPolicy.sortsBefore
        for i in items.indices {
            #expect(!lt(items[i], items[i]), "Irreflexivity failed for \(items[i].key)")
            for j in items.indices {
                if lt(items[i], items[j]) {
                    #expect(!lt(items[j], items[i]), "Antisymmetry failed for \(items[i].key), \(items[j].key)")
                }
                for k in items.indices where lt(items[i], items[j]) && lt(items[j], items[k]) {
                    #expect(lt(items[i], items[k]), "Transitivity failed for \(items[i].key) < \(items[j].key) < \(items[k].key)")
                }
            }
        }
    }
}
