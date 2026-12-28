import Foundation
import HappyClawKit
import Testing
@testable import HappyClawDemo

struct DreamMutationDemoTests {
    @Test func perWorkspaceConfigPreviewApplyAndUndo() async throws {
        let hub = DemoHub(configuration: .init(replyStepDelayMs: 0))
        let client = hub.makeAPIClient()
        let jid = "web:a"
        let config = try await client.updateMemoryDreamConfig(workspaceJid: jid, enabled: false, mode: .propose)
        #expect(!config.enabled && config.mode == .propose)
        let before = try await client.fetchWorkspaceMemoryDreamStatus(workspaceJid: jid)
        #expect(before?.config == config)
        let other = try await client.fetchWorkspaceMemoryDreamStatus(workspaceJid: "web:b")
        #expect(other?.config.enabled == true)
        let preview = try await client.runMemoryDream(workspaceJid: jid, dryRun: true)
        #expect(preview.run?.status == .dryRun)
        #expect(preview.run?.operations.first?.evidence?.first?.quote.isEmpty == false)
        let after = try await client.fetchWorkspaceMemoryDreamStatus(workspaceJid: jid, forceFresh: true)
        #expect(before == after)
        let result = try await client.runMemoryDream(workspaceJid: jid)
        let run = try #require(result.run)
        #expect(run.status == .changed && run.undoState == .available)
        let changed = try await client.fetchWorkspaceMemoryDreamStatus(workspaceJid: jid, forceFresh: true)
        #expect(changed?.latestRun == run)
        #expect(changed?.state.lastRunId == run.id)
        #expect(changed?.state.lastConsolidatedAt != before?.state.lastConsolidatedAt)
        let afterRunItems = try await client.fetchMemoryItemsFresh(workspaceJid: jid)
        #expect(afterRunItems.contains { $0.id == "dream-\(run.id)" })
        let undo = try await client.undoMemoryDreamRun(workspaceJid: jid, runId: run.id)
        #expect(undo.restoredCount == 1)
        #expect(undo.run.undoState == .undone && undo.run.undoneAt != nil)
        let afterUndoItems = try await client.fetchMemoryItemsFresh(workspaceJid: jid)
        #expect(!afterUndoItems.contains { $0.id == "dream-\(run.id)" })
        // Undoing seeded demo-dream-run-1 also restores a concrete memory item.
        let seededUndo = try await client.undoMemoryDreamRun(workspaceJid: jid, runId: "demo-dream-run-1")
        #expect(seededUndo.run.undoState == .undone)
        let afterSeededUndo = try await client.fetchMemoryItemsFresh(workspaceJid: jid)
        #expect(afterSeededUndo.contains { $0.id == "restored-demo-dream-run-1" })
        do {
            _ = try await client.undoMemoryDreamRun(workspaceJid: jid, runId: run.id)
            Issue.record("Repeated undo succeeded")
        } catch {
            #expect(MemoryDreamActionError.from(error) == .undoUnavailable(message: "该整理批次不可撤回。"))
        }
    }

    @Test func undoConflictAndExpiry() async throws {
        let hub = DemoHub(configuration: .init(replyStepDelayMs: 0))
        hub.lock.withLock {
            hub.state.dreamsByWorkspace["web:a"] = .init(workspaceJid: "web:a", runs: [
                .init(id: "c", status: .changed, undoState: .conflict),
                .init(id: "e", status: .changed, undoState: .expired)
            ])
        }
        let client = hub.makeAPIClient()
        let expected: [String: MemoryDreamActionError] = [
            "c": .undoConflict(message: "部分记忆在整理后被手动编辑，已取消撤回以避免覆盖后续修改。"),
            "e": .undoExpired(message: "该整理批次已超过 45 天撤回窗口。"),
            "missing": .unsupportedOrForbidden(status: 404)
        ]
        for (id, failure) in expected {
            do {
                _ = try await client.undoMemoryDreamRun(workspaceJid: "web:a", runId: id)
                Issue.record("Unexpected success")
            } catch {
                #expect(MemoryDreamActionError.from(error) == failure)
            }
        }
    }
}
