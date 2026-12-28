import Foundation
import HappyClawKit

extension DemoHub {
    func handleDream(method: String, jid: String, tail: [String], url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        lock.withLock {
            let status = state.dreamsByWorkspace[jid] ?? HappyClawFixtures.memoryDreamStatus(workspaceJid: jid)
            state.dreamsByWorkspace[jid] = status
            if method == "GET", tail == ["dream"] { return encodableOK(url, status) }
            if method == "PATCH", tail == ["dream", "config"] {
                let old = status.config
                let config = MemoryDreamConfig(
                    enabled: body["enabled"] as? Bool ?? old.enabled,
                    mode: (body["mode"] as? String).flatMap(MemoryDreamMode.init(rawValue:)) ?? old.mode,
                    minHours: old.minHours, minSessions: old.minSessions, modelConfigId: old.modelConfigId, model: old.model
                )
                state.dreamsByWorkspace[jid] = WorkspaceMemoryDreamStatus(
                    workspaceJid: jid, config: config, state: status.state, metrics: status.metrics, runs: status.runs
                )
                return encodableOK(url, ["config": config])
            }
            if method == "POST", tail == ["dream", "run"] {
                let preview = body["dryRun"] as? Bool == true
                let run = demoDreamRun(jid: jid, preview: preview)
                var snapshot = status.state
                if !preview {
                    snapshot = MemoryDreamStateSnapshot(
                        lastConsolidatedAt: run.finishedAt, lastMessageTimestamp: snapshot.lastMessageTimestamp,
                        lastStoreRevision: snapshot.lastStoreRevision + 1, lastStatus: .changed, lastRunId: run.id
                    )
                    state.dreamsByWorkspace[jid] = WorkspaceMemoryDreamStatus(
                        workspaceJid: jid, config: status.config, state: snapshot, metrics: status.metrics, runs: [run] + status.runs
                    )
                    if let created = run.operations.first {
                        var memories = state.memoriesByWorkspace[jid] ?? HappyClawFixtures.memories
                        let item = WorkspaceMemoryItem(
                            id: "dream-\(run.id)",
                            kind: created.kind ?? .decision,
                            title: created.title ?? "发布前验证",
                            content: created.content ?? "",
                            updatedAt: run.finishedAt
                        )
                        memories.removeAll { $0.id == item.id }
                        memories.insert(item, at: 0)
                        state.memoriesByWorkspace[jid] = memories
                    }
                }
                return encodableOK(url, MemoryDreamRunResult(skipped: false, run: run, state: snapshot))
            }
            guard method == "POST", tail.count == 4, tail.prefix(2) == ["dream", "runs"], tail.last == "undo",
                  let run = status.runs.first(where: { $0.id == tail[2] }) else {
                return jsonError(url, status: 404, message: "未找到整理批次")
            }
            switch run.undoState {
            case .conflict:
                return jsonError(url, status: 409, message: "undo_conflict", explanation: "部分记忆在整理后被手动编辑，已取消撤回以避免覆盖后续修改。")
            case .expired:
                return jsonError(url, status: 409, message: "undo_expired", explanation: "该整理批次已超过 45 天撤回窗口。")
            case .available: break
            default:
                return jsonError(url, status: 409, message: "undo_unavailable", explanation: "该整理批次不可撤回。")
            }
            let undone = MemoryDreamRunRecord(
                id: run.id, workspaceJid: jid, trigger: run.trigger, status: run.status, reason: run.reason, model: run.model,
                startedAt: run.startedAt, finishedAt: run.finishedAt, summary: run.summary, stats: run.stats,
                undoState: .undone, undoneAt: isoNow(), operations: run.operations
            )
            state.dreamsByWorkspace[jid] = WorkspaceMemoryDreamStatus(
                workspaceJid: jid, config: status.config, state: status.state, metrics: status.metrics,
                runs: status.runs.map { $0.id == run.id ? undone : $0 }
            )
            var memories = state.memoriesByWorkspace[jid] ?? HappyClawFixtures.memories
            let createdID = "dream-\(run.id)"
            if memories.contains(where: { $0.id == createdID }) {
                memories.removeAll { $0.id == createdID }
            } else if run.id == "demo-dream-run-1" {
                let restoredID = "restored-\(run.id)"
                if !memories.contains(where: { $0.id == restoredID }) {
                    memories.insert(
                        WorkspaceMemoryItem(
                            id: restoredID,
                            kind: .fact,
                            title: "合并前架构事实（已恢复）",
                            content: "自动整理合并前保留的原始架构事实记录。",
                            updatedAt: isoNow()
                        ),
                        at: 0
                    )
                }
            }
            state.memoriesByWorkspace[jid] = memories
            let count = run.stats.map { $0.created + $0.updated + $0.superseded + $0.forgotten } ?? 0
            return encodableOK(url, MemoryDreamUndoResult(run: undone, restoredCount: max(1, count)))
        }
    }

    private func demoDreamRun(jid: String, preview: Bool) -> MemoryDreamRunRecord {
        let now = isoNow()
        let operation = MemoryDreamPlannedOperation(
            op: .create, kind: .decision, title: "发布前验证", content: "每次发布前在手机和平板上检查关键流程。",
            reason: "最近两次发布采用了相同的验收标准。", sourceMessageIds: ["demo-release"],
            evidence: [.init(messageId: "demo-release", quote: "以后发版前手机和平板都要走一遍关键流程。")]
        )
        return MemoryDreamRunRecord(
            id: UUID().uuidString, workspaceJid: jid, trigger: preview ? "dry_run" : "manual",
            status: preview ? .dryRun : .changed, startedAt: now, finishedAt: now,
            summary: preview ? "建议新增 1 条发布决策。" : "已新增 1 条发布决策。",
            stats: .init(sessionsScanned: 2, messagesInspected: 8, created: preview ? 0 : 1, proposed: preview ? 1 : 0),
            undoState: preview ? .none : .available, operations: [operation]
        )
    }
}
