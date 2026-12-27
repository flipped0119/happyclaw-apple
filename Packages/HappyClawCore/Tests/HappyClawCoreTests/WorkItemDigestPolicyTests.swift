import Foundation
import HappyClawCore
import HappyClawKit
import Testing

@Suite("WorkItemDigestPolicy · One Digest 分组、计数、证据缺失与模型简标")
struct WorkItemDigestPolicyTests {
    @Test("One Digest 动作桶按 needsYou → running → ready → problem 分组并省略空分组")
    func oneDigestGroupingAndCounts() {
        let items: [WorkItem] = [
            WorkItem(id: "r1", title: "运行中 1", status: "open", workspaceJid: "web:a", stage: "working", origin: "delegated"),
            WorkItem(id: "n1", title: "待批准", status: "open", workspaceJid: "web:a", stage: "approval", origin: "delegated"),
            WorkItem(id: "n2", title: "等你回答", status: "open", workspaceJid: "web:b", stage: "answer", attention: "选哪个方案？", origin: "team"),
            WorkItem(id: "n3", title: "受阻汇报", status: "open", workspaceJid: "web:a", stage: "working", origin: "delegated", lastReport: "blocked"),
            WorkItem(
                id: "d1", title: "已完成缺证据", status: "ended", workspaceJid: "web:a", stage: "ended",
                origin: "delegated", lastEvidence: nil, evidenceStatus: nil, lastReport: "ready", outcome: "completed"
            ),
            WorkItem(
                id: "d2", title: "已完成有证据", status: "ended", workspaceJid: "web:b", stage: "ended",
                origin: "delegated", lastEvidence: "swift test ok", evidenceStatus: "present", lastReport: "ready", outcome: "completed"
            ),
            WorkItem(id: "p1", title: "已停止", status: "ended", workspaceJid: "web:a", stage: "ended", origin: "delegated", outcome: "stopped"),
            WorkItem(id: "p2", title: "运行失败", status: "open", workspaceJid: "web:a", stage: "failed", origin: "delegated", lastReport: "failed"),
            WorkItem(id: "r2", title: "运行中 2", status: "open", workspaceJid: "web:b", stage: "idle", origin: "delegated"),
        ]

        let digest = WorkItemPolicy.digest(for: items)
        #expect(digest.sections.map(\.bucket) == [.needsYou, .running, .ready, .problem])
        #expect(digest.items(for: .needsYou).map(\.id) == ["n1", "n2", "n3"])
        #expect(digest.items(for: .running).map(\.id) == ["r1", "r2"])
        #expect(digest.items(for: .ready).map(\.id) == ["d1", "d2"])
        #expect(digest.items(for: .problem).map(\.id) == ["p1", "p2"])

        #expect(digest.counts.needsYou == 3)
        #expect(digest.counts.running == 2)
        #expect(digest.counts.ready == 2)
        #expect(digest.counts.problem == 2)
        #expect(digest.counts.total == 9)
        #expect(digest.counts.missingEvidence == 1)
        #expect(digest.counts.count(for: .needsYou) == 3)
        #expect(digest.counts.count(for: .running) == 2)
        #expect(digest.counts.count(for: .ready) == 2)
        #expect(digest.counts.count(for: .problem) == 2)

        // Filtering to a workspace with only running + ready omits empty needsYou & problem sections
        let wsBOnly = WorkItemPolicy.digest(for: items.filter { $0.id == "d2" || $0.id == "r2" }, workspaceJid: "web:b")
        #expect(wsBOnly.sections.map(\.bucket) == [.running, .ready])
        #expect(wsBOnly.counts.total == 2)
        #expect(wsBOnly.counts.missingEvidence == 0)
    }

    @Test("ended + outcome(failed/stopped) 在 presentation 与 digestBucket 中均正确归类为异常")
    func endedOutcomePresentationAndBucket() {
        let endedFailed = WorkItem(id: "ef", title: "失败结束", status: "ended", stage: "ended", origin: "delegated", outcome: "failed")
        #expect(WorkItemPolicy.digestBucket(for: endedFailed) == .problem)
        let pFailed = WorkItemPolicy.presentation(for: endedFailed)
        #expect(pFailed.visualState == .failed)
        #expect(pFailed.stageLabel == "失败")
        #expect(pFailed.tone == .danger)

        let endedStopped = WorkItem(id: "es", title: "停止结束", status: "ended", stage: "ended", origin: "delegated", outcome: "stopped")
        #expect(WorkItemPolicy.digestBucket(for: endedStopped) == .problem)
        let pStopped = WorkItemPolicy.presentation(for: endedStopped)
        #expect(pStopped.visualState == .stopped)
        #expect(pStopped.stageLabel == "已停止")

        // Stale non-terminal stage with ended status + failed/stopped outcome must STILL show failed/stopped (not green 已结束)
        let staleStageFailed = WorkItem(id: "ssf", title: "滞后阶段失败", status: "ended", stage: "working", origin: "delegated", outcome: "failed")
        #expect(WorkItemPolicy.digestBucket(for: staleStageFailed) == .problem)
        let pStaleFailed = WorkItemPolicy.presentation(for: staleStageFailed)
        #expect(pStaleFailed.visualState == .failed)
        #expect(pStaleFailed.stageLabel == "失败")
        #expect(pStaleFailed.tone == .danger)

        let staleStageStopped = WorkItem(id: "sss", title: "滞后阶段停止", status: "ended", stage: "approval", origin: "delegated", outcome: "stopped")
        #expect(WorkItemPolicy.digestBucket(for: staleStageStopped) == .problem)
        let pStaleStopped = WorkItemPolicy.presentation(for: staleStageStopped)
        #expect(pStaleStopped.visualState == .stopped)
        #expect(pStaleStopped.stageLabel == "已停止")
    }

    @Test("isMissingEvidence 仅在 delegated 项缺少验证证据时为 true")
    func missingEvidencePredicate() {
        let delegatedMissing = WorkItem(
            id: "dm", title: "委派缺证据", status: "ended", origin: "delegated",
            evidenceStatus: "missing", lastReport: "ready", outcome: "completed"
        )
        let teamReady = WorkItem(
            id: "tm", title: "团队完成", status: "ended", origin: "team",
            evidenceStatus: "missing", lastReport: "ready", outcome: "completed"
        )
        let delegatedPresent = WorkItem(
            id: "dp", title: "委派有证据", status: "ended", origin: "delegated",
            lastEvidence: "xcodebuild test -> passed", evidenceStatus: "present", lastReport: "ready", outcome: "completed"
        )
        #expect(WorkItemPolicy.isMissingEvidence(delegatedMissing) == true)
        #expect(WorkItemPolicy.isMissingEvidence(teamReady) == false)
        #expect(WorkItemPolicy.isMissingEvidence(delegatedPresent) == false)
    }

    @Test("shortModelLabel 正确格式化模型与推理档位")
    func shortModelLabelFormatting() {
        #expect(WorkItemPolicy.shortModelLabel(model: "claude-opus-4-6", effort: "high") == "Opus 4.6 · high")
        #expect(WorkItemPolicy.shortModelLabel(model: "claude-opus-4-6[1m]", effort: "high") == "Opus 4.6 · high")
        #expect(WorkItemPolicy.shortModelLabel(model: "claude-sonnet-4-20250514", effort: nil) == "Sonnet 4")
        #expect(WorkItemPolicy.shortModelLabel(model: "claude-sonnet-4-6", effort: nil) == "Sonnet 4.6")
        #expect(WorkItemPolicy.shortModelLabel(model: "gpt-5.4", effort: "xhigh") == "gpt-5.4 · xhigh")
        #expect(WorkItemPolicy.shortModelLabel(model: nil, effort: "medium") == "推理 medium")
        #expect(WorkItemPolicy.shortModelLabel(model: "  ", effort: " ") == nil)
    }
}
