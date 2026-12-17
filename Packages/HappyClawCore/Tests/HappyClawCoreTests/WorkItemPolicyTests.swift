import Foundation
import HappyClawCore
import HappyClawKit
import Testing

@Suite("WorkItemPolicy 过滤、聚合与状态展示")
struct WorkItemPolicyTests {
    @Test("基于 stage ?? status 准确映射全部运行态、待人工态与终态")
    func workItemPresentationMapsAllStagesAndLegacyStatuses() {
        let working = WorkItem(id: "1", title: "构建", status: "open", summary: "编译中", stage: "working")
        let pWorking = WorkItemPolicy.presentation(for: working)
        #expect(pWorking.visualState == .working)
        #expect(pWorking.symbolName == "circle.dotted")
        #expect(pWorking.stageLabel == "工作中")
        #expect(pWorking.tone == .accent)
        #expect(pWorking.showsActivityDot)
        #expect(pWorking.previewText == "编译中")

        let legacyRunning = WorkItem(id: "1b", title: "旧运行态", status: "running")
        #expect(WorkItemPolicy.presentation(for: legacyRunning).visualState == .working)
        let plainOpen = WorkItem(id: "1c", title: "开放态", status: "open")
        #expect(WorkItemPolicy.presentation(for: plainOpen).visualState == .working)

        let idle = WorkItem(id: "2", title: "等待中", status: "open", stage: "idle")
        let pIdle = WorkItemPolicy.presentation(for: idle)
        #expect(pIdle.visualState == .idle)
        #expect(pIdle.symbolName == "clock")
        #expect(pIdle.stageLabel == "等待中")
        #expect(pIdle.tone == .neutral)
        #expect(!pIdle.showsActivityDot)

        let approval = WorkItem(id: "3", title: "审批", status: "open", stage: "approval")
        let pApproval = WorkItemPolicy.presentation(for: approval)
        #expect(pApproval.visualState == .needsHuman)
        #expect(pApproval.symbolName == "checkmark.seal.fill")
        #expect(pApproval.stageLabel == "待批准")
        #expect(pApproval.tone == .warning)

        let waitingHuman = WorkItem(id: "3b", title: "旧待确认", status: "waiting_human")
        #expect(WorkItemPolicy.presentation(for: waitingHuman).visualState == .needsHuman)
        #expect(WorkItemPolicy.presentation(for: waitingHuman).stageLabel == "待批准")

        let answer = WorkItem(id: "4", title: "待回答", status: "open", summary: "背景摘要", stage: "answer", attention: "请确认发布分支？")
        let pAnswer = WorkItemPolicy.presentation(for: answer)
        #expect(pAnswer.visualState == .needsHuman)
        #expect(pAnswer.symbolName == "questionmark.bubble.fill")
        #expect(pAnswer.stageLabel == "等你回答")
        #expect(pAnswer.tone == .warning)
        #expect(pAnswer.previewText == "请确认发布分支？")

        let blocked = WorkItem(id: "5", title: "受阻", status: "open", stage: "blocked")
        let pBlocked = WorkItemPolicy.presentation(for: blocked)
        #expect(pBlocked.visualState == .needsHuman)
        #expect(pBlocked.symbolName == "exclamationmark.triangle.fill")
        #expect(pBlocked.stageLabel == "受阻")
        #expect(pBlocked.tone == .warning)

        let ready = WorkItem(id: "6", title: "就绪", status: "open", stage: "ready")
        let pReady = WorkItemPolicy.presentation(for: ready)
        #expect(pReady.visualState == .completed)
        #expect(pReady.symbolName == "checkmark.circle.fill")
        #expect(pReady.stageLabel == "已完成")
        #expect(pReady.tone == .success)

        let ended = WorkItem(id: "7", title: "已结束", status: "ended", stage: "ended")
        #expect(WorkItemPolicy.presentation(for: ended).visualState == .completed)
        #expect(WorkItemPolicy.presentation(for: ended).stageLabel == "已结束")

        let staleEndedApproval = WorkItem(id: "7b", title: "旧阶段已结束", status: "ended", stage: "approval")
        #expect(WorkItemPolicy.presentation(for: staleEndedApproval).visualState == .completed)
        #expect(WorkItemPolicy.presentation(for: staleEndedApproval).stageLabel == "已结束")

        let stopped = WorkItem(id: "8", title: "已停止", status: "ended", stage: "stopped")
        let pStopped = WorkItemPolicy.presentation(for: stopped)
        #expect(pStopped.visualState == .stopped)
        #expect(pStopped.symbolName == "stop.circle.fill")
        #expect(pStopped.stageLabel == "已停止")
        #expect(pStopped.tone == .neutral)

        let failed = WorkItem(id: "9", title: "执行失败", status: "open", stage: "failed")
        let pFailed = WorkItemPolicy.presentation(for: failed)
        #expect(pFailed.visualState == .failed)
        #expect(pFailed.symbolName == "exclamationmark.circle.fill")
        #expect(pFailed.stageLabel == "失败")
        #expect(pFailed.tone == .danger)
    }

    @Test("筛选策略按进行中/待我处理/已结束互斥分区并支持工作区与关键字搜索")
    func workItemFilterPartitionsAndSearchesAccurately() {
        let items: [WorkItem] = [
            WorkItem(id: "run", title: "同步代码", status: "open", workspaceName: nil, summary: "拉取主干", workspaceJid: "web:a", stage: "working"),
            WorkItem(id: "idle", title: "等待调度", status: "open", workspaceName: "Beta", summary: "排队", workspaceJid: "web:b", stage: "idle"),
            WorkItem(id: "approve", title: "批准发布", status: "open", workspaceName: "Alpha", workspaceJid: "web:a", stage: "approval"),
            WorkItem(id: "answer", title: "确认方案", status: "open", workspaceName: "Beta", workspaceJid: "web:b", stage: "answer", attention: "选方案 A 还是 B"),
            WorkItem(id: "open-fail", title: "失败待处理", status: "open", workspaceName: "Alpha", workspaceJid: "web:a", stage: "failed"),
            WorkItem(id: "done", title: "归档日志", status: "ended", workspaceName: "Alpha", workspaceJid: "web:a", stage: "ended"),
            WorkItem(id: "stop", title: "中止任务", status: "ended", workspaceName: "Beta", workspaceJid: "web:b", stage: "stopped"),
        ]
        let names = ["web:a": "Alpha", "web:b": "Beta"]

        let counts = WorkItemPolicy.counts(in: items)
        #expect(counts.all == 7)
        #expect(counts.inProgress == 2)
        #expect(counts.needsMe == 3)
        #expect(counts.ended == 2)
        #expect(counts.all == counts.inProgress + counts.needsMe + counts.ended)

        #expect(WorkItemPolicy.filter(items, by: .inProgress).map(\.id) == ["run", "idle"])
        #expect(WorkItemPolicy.filter(items, by: .needsMe).map(\.id) == ["approve", "answer", "open-fail"])
        #expect(WorkItemPolicy.filter(items, by: .ended).map(\.id) == ["done", "stop"])

        // Workspace filter + search matching resolved workspace name and attention text
        #expect(WorkItemPolicy.filter(items, by: .all, workspaceJid: "web:a").map(\.id) == ["run", "approve", "open-fail", "done"])
        #expect(WorkItemPolicy.filter(items, by: .all, query: "alpha", workspaceNamesByJid: names).map(\.id) == ["run", "approve", "open-fail", "done"])
        #expect(WorkItemPolicy.filter(items, by: .needsMe, query: "方案 a").map(\.id) == ["answer"])
    }

    @Test("聚合跨工作区去重并按 updatedAt 倒序排列，最新详情胜出")
    func workItemAggregateDeduplicatesAndSortsByUpdatedAtDescending() {
        let staleA = WorkItem(id: "a", title: "任务 A", status: "open", updatedAt: "2026-12-05T10:00:00Z", workspaceJid: "web:1", stage: "approval")
        let freshA = WorkItem(id: "a", title: "任务 A", status: "open", updatedAt: "2026-12-05T10:05:00.500Z", workspaceJid: "web:1", stage: "working")
        let itemB = WorkItem(id: "b", title: "任务 B", status: "ended", updatedAt: "2026-12-05T11:00:00Z", workspaceJid: "web:2", stage: "ended")
        let itemC = WorkItem(id: "c", title: "任务 C", status: "open", updatedAt: "2026-12-05T09:00:00Z", workspaceJid: "web:3", stage: "idle")

        let aggregated = WorkItemPolicy.aggregate(
            workspaceItems: [[staleA, itemC], [itemB]],
            needsMeItems: [staleA],
            latestByID: ["a": freshA]
        )

        #expect(aggregated.map(\.id) == ["b", "a", "c"])
        #expect(aggregated.first(where: { $0.id == "a" })?.stage == "working")

        let knownWorkspaces = [
            WorkspaceGroup(jid: "web:2", name: "二号", folder: "2"),
            WorkspaceGroup(jid: "web:1", name: "一号", folder: "1"),
        ]
        #expect(WorkItemPolicy.availableWorkspaceJids(in: aggregated, knownWorkspaces: knownWorkspaces) == ["web:2", "web:1", "web:3"])

        // Stale latestByID entry must NOT overwrite a newer workspace item
        let newerWorkspaceA = WorkItem(id: "a", title: "任务 A", status: "ended", updatedAt: "2026-12-05T12:00:00Z", workspaceJid: "web:1", stage: "ended")
        let aggregatedWithStaleLatest = WorkItemPolicy.aggregate(
            workspaceItems: [[newerWorkspaceA]],
            needsMeItems: [],
            latestByID: ["a": staleA]
        )
        #expect(aggregatedWithStaleLatest.first?.status == "ended")
    }

    @Test("混合 ISO8601 与不可解析/缺失时间戳满足严格弱序，且终态 status 覆盖滞后 stage")
    func workItemTimestampOrderingIsStrictWeakOrderAndTerminalStatusOverridesStaleStage() {
        // Exact triple that broke strict weak ordering before TimestampSortKey:
        let itemA = WorkItem(id: "A", title: "A", status: "open", updatedAt: "2026-12-05T01:00:00Z", stage: "working")
        let itemB = WorkItem(id: "B", title: "B", status: "open", updatedAt: "2026-12-05T01:00:00.500Z", stage: "working")
        let itemC = WorkItem(id: "C", title: "C", status: "open", updatedAt: "2026-12-05T01:00:00.900", stage: "working")
        let itemD = WorkItem(id: "D", title: "D", status: "open", updatedAt: "昨天", stage: "working")
        let itemE = WorkItem(id: "E", title: "E", status: "open", updatedAt: nil, stage: "working")
        let itemF = WorkItem(id: "F", title: "F", status: "open", updatedAt: "2026-12-05T09:00:00+08:00", stage: "working")

        let all = [itemC, itemE, itemA, itemD, itemB, itemF]
        // Verify irreflexivity, asymmetry, and transitivity across every pair and triple
        for x in all {
            #expect(!WorkItemPolicy.isStrictlyNewer(x, than: x))
            for y in all where WorkItemPolicy.isStrictlyNewer(x, than: y) {
                #expect(!WorkItemPolicy.isStrictlyNewer(y, than: x))
                for z in all where WorkItemPolicy.isStrictlyNewer(y, than: z) {
                    #expect(WorkItemPolicy.isStrictlyNewer(x, than: z))
                }
            }
        }
        // Parsed ISO8601 timestamps strictly precede unparseable strings and nil
        let sorted = WorkItemPolicy.sortByUpdatedAtDescending(all)
        #expect(sorted.map(\.id) == ["B", "A", "F", "D", "C", "E"])

        // Terminal status overrides stale non-terminal stage
        let completedStale = WorkItem(id: "cs", title: "完成", status: "completed", stage: "working")
        #expect(WorkItemPolicy.isEnded(completedStale))
        #expect(WorkItemPolicy.presentation(for: completedStale).visualState == .completed)
        #expect(WorkItemPolicy.presentation(for: completedStale).stageLabel == "已完成")

        let failedStale = WorkItem(id: "fs", title: "失败", status: "failed", stage: "working")
        #expect(WorkItemPolicy.isEnded(failedStale))
        #expect(WorkItemPolicy.presentation(for: failedStale).visualState == .failed)
        #expect(WorkItemPolicy.presentation(for: failedStale).stageLabel == "失败")
    }
}
