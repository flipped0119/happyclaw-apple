import Foundation
import HappyClawKit

/// Background-task workers folded under their parent conversation (`--demo-work-items`): the
/// main conversation delegated tasks in every phase, "Liquid Glass 视觉验收" has only finished
/// ones, and one worker's parent is gone (shown on its own with a "#N 后台任务" tag).
public enum WorkItemFoldingFixtures {
    public static let workspaceJid = "web:home"

    private static func worker(_ id: String, _ name: String, minute: Int, status: String = "idle", preview: String) -> SessionInfo {
        let time = String(format: "2026-12-05T11:%02d:00Z", minute)
        return SessionInfo(
            id: id, name: name, kind: "conversation", status: status,
            createdAt: "2026-12-05T10:00:00Z", lastActiveAt: time,
            lastMessagePreview: preview, sourceKind: "work_item"
        )
    }

    public static let sessions: [SessionInfo] = [
        worker("wk-answer", "核对 MCP 诊断接口字段", minute: 27, preview: "需要确认是否保留旧字段"),
        worker("wk-migrate", "迁移会话列表折叠策略", minute: 26, status: "running", preview: "正在补充分组单测"),
        worker("wk-ci", "等待 CI 结果后汇总", minute: 18, preview: "CI 排队中"),
        worker("wk-report", "导出渠道用量报表", minute: 5, preview: "已导出 CSV"),
        worker("wk-stopped", "清理旧版缓存目录", minute: 2, preview: "已停止"),
        worker("wk-palette", "生成翡翠青色板对比图", minute: 8, preview: "已生成 6 张对比图"),
        worker("wk-orphan", "整理上周会议纪要", minute: 24, status: "running", preview: "汇总中"),
    ]

    private static func item(
        _ id: String, seq: Int, worker: String, origin: String?, title: String, status: String = "open",
        stage: String, minute: Int, summary: String? = nil, attention: String? = nil
    ) -> WorkItem {
        let time = String(format: "2026-12-05T11:%02d:00Z", minute)
        let ended = status == "ended"
        return WorkItem(
            id: id, title: title, status: status, workspaceName: "HappyClaw Home", summary: summary,
            updatedAt: time, workspaceJid: workspaceJid, agentId: worker, stage: stage, attention: attention,
            origin: "delegated", originAgentId: origin, endedAt: ended ? time : nil, seq: seq
        )
    }

    public static let workItems: [WorkItem] = [
        item("wif-5", seq: 5, worker: "wk-answer", origin: "main", title: "核对 MCP 诊断接口字段",
             stage: "answer", minute: 27, attention: "旧字段 last_error 还要保留一个版本吗？"),
        item("wif-6", seq: 6, worker: "wk-migrate", origin: "main", title: "迁移会话列表折叠策略",
             stage: "working", minute: 26, summary: "正在补充分组与孤儿任务的单测"),
        item("wif-7", seq: 7, worker: "wk-ci", origin: "main", title: "等待 CI 结果后汇总",
             stage: "idle", minute: 18, summary: "CI 排队中，结果出来后汇报"),
        item("wif-3", seq: 3, worker: "wk-report", origin: "main", title: "导出渠道用量报表",
             status: "ended", stage: "ended", minute: 5, summary: "已导出 CSV 并发送至运维群"),
        item("wif-4", seq: 4, worker: "wk-stopped", origin: "main", title: "清理旧版缓存目录",
             status: "ended", stage: "stopped", minute: 2),
        item("wif-2", seq: 2, worker: "wk-palette", origin: "sess-design", title: "生成翡翠青色板对比图",
             status: "ended", stage: "ended", minute: 8, summary: "已生成 6 张对比图"),
        item("wif-8", seq: 8, worker: "wk-orphan", origin: "deleted-session", title: "整理上周会议纪要",
             stage: "working", minute: 24, summary: "正在汇总三场会议的结论"),
    ]
}
