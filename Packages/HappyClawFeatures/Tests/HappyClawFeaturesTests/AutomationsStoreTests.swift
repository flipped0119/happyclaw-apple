import HappyClawKit
import Testing
@testable import HappyClawFeatures

@MainActor
struct AutomationsStoreTests {
    @Test("实时运行终态和已读确认不会被迟到的账本覆盖")
    func automationRunLedgerKeepsLiveStatusAndReadMarker() {
        let store = AutomationsStore()
        store.replaceItems([AutomationItem(id: "job", name: "检查")])
        let first = store.runRevision(id: "job")
        store.recordRun(id: "job", run: AutomationRunRecord(id: "recent", status: "failed"))
        store.markRunsRead(id: "job", runIDs: ["recent"], at: "2026-12-09T01:00:00Z")
        store.applyFetchedRuns([
            AutomationRunRecord(id: "recent", status: "running"),
            AutomationRunRecord(id: "earlier", status: "succeeded"),
            AutomationRunRecord(id: "earlier", status: "running"),
        ], id: "job", startedAt: first)
        #expect(store.runsByID["job"]?.map(\.id) == ["recent", "earlier"])
        #expect(store.runsByID["job"]?.first?.status == "failed")
        #expect(store.runsByID["job"]?.first?.readAt == "2026-12-09T01:00:00Z")
    }

    @Test("已删除的自动化不会被旧列表、迟到的 HTTP 或 WebSocket 运行记录重建")
    func deletedAutomationCannotReappearThroughStaleSnapshots() {
        let store = AutomationsStore()
        let job = AutomationItem(id: "deleted", name: "旧任务")
        store.replaceItems([job])
        let revision = store.runRevision(id: job.id)
        store.recordRun(id: job.id, run: AutomationRunRecord(id: "initial", status: "running"))
        store.recordDeletion(id: job.id)
        store.replaceItems([job])
        store.applyFetchedRuns([AutomationRunRecord(id: "rest", status: "succeeded")], id: job.id, startedAt: revision)
        store.recordRun(id: job.id, run: AutomationRunRecord(id: "socket", status: "failed"))
        #expect(store.items.isEmpty)
        #expect(store.runsByID[job.id] == nil)
    }
}
