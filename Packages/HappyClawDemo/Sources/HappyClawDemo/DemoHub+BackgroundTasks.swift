import Foundation
import HappyClawKit
import HappyClawCore

private struct DemoBackgroundTasksEnvelope: Encodable {
    let tasks: [SessionBackgroundTask]
}

extension DemoHub {
    static let demoHomeSessionKey = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main")
    static let demoRunningMCPTaskId = "demo-bg-mcp-03"
    static let demoRunningBashTaskId = "demo-bg-bash-01"
    static let demoCompletedAgentTaskId = "demo-bg-agent-02"

    static func defaultBackgroundTasksBySessionKey(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> [String: [SessionBackgroundTask]] {
        let runningStarted = nowMs - 42_000
        let completedStarted = nowMs - 240_000
        let completedEnded = nowMs - 195_000
        let tasks: [SessionBackgroundTask] = [
            SessionBackgroundTask(
                id: demoRunningBashTaskId,
                taskType: "local_bash",
                title: "swift test --filter HappyClawKitTests",
                command: "swift test --package-path Packages/HappyClawKit --filter BackgroundTask",
                status: .running,
                startedAt: runningStarted,
                updatedAt: nowMs - 2_000,
                endedAt: nil,
                summary: "正在运行后台任务协议与解码测试套件…",
                hasOutputFile: true,
                lastToolName: "Bash",
                usage: SessionBackgroundTaskUsage(totalTokens: 3_420, toolUses: 2, durationMs: 42_000),
                hasLiveOutput: true
            ),
            SessionBackgroundTask(
                id: demoCompletedAgentTaskId,
                taskType: "local_agent",
                title: "检查跨包依赖与工程守卫",
                command: nil,
                status: .completed,
                startedAt: completedStarted,
                updatedAt: completedEnded,
                endedAt: completedEnded,
                summary: "架构与崩溃安全守卫 100% 通过",
                hasOutputFile: true,
                lastToolName: "Bash",
                usage: SessionBackgroundTaskUsage(totalTokens: 11_850, toolUses: 5, durationMs: 45_000),
                subagentType: "Explore",
                hasSubagentTrace: true
            ),
            SessionBackgroundTask(
                id: demoRunningMCPTaskId, taskType: "mcp_task", title: "", status: .running,
                startedAt: runningStarted, updatedAt: nowMs,
                summary: "正在通过原生 MCP 后台任务拉取工具索引…"
            ),
        ]
        return [demoHomeSessionKey: tasks]
    }

    static func defaultBackgroundTaskOutputsByKey() -> [String: BackgroundTaskOutputTail] {
        let bashLog = """
        [00:00] Building for debugging...
        [00:08] Build complete! (8.12s)
        [00:09] Test Suite 'BackgroundTasksContractTests' started.
        [00:12] ✔ Test decodeSessionBackgroundTask() passed after 0.004 seconds.
        [00:14] ✔ Test parseBackgroundTasksUpdatedWSFrame() passed after 0.002 seconds.
        [00:19] ✔ Test listBackgroundTasksDegrades404() passed after 0.006 seconds.
        [00:26] Running live streaming output tail verification...
        """
        let agentLog = """
        [00:01] Running ci/check_engineering_guards.sh...
        [00:05] All engineering & crash-safety guards passed.
        [00:06] Running ci/check_architecture_guards.sh...
        [00:18] Architecture guards passed.
        """
        return [
            "\(demoHomeSessionKey)::\(demoRunningBashTaskId)": BackgroundTaskOutputTail(
                text: bashLog,
                truncated: false,
                totalBytes: bashLog.utf8.count,
                missing: false,
                binary: false,
                liveSource: .sdkControl
            ),
            "\(demoHomeSessionKey)::\(demoCompletedAgentTaskId)": BackgroundTaskOutputTail(
                text: agentLog,
                truncated: false,
                totalBytes: agentLog.utf8.count,
                missing: false,
                binary: false,
                subagentTrace: BackgroundTaskSubagentTrace(
                    recentTools: [
                        .init(id: "read", text: "工具 Read (Package.swift)"),
                        .init(id: "audit", text: "技能 依赖审查", kind: "skill"),
                        .init(id: "guards", text: "工具 Bash (ci/check_architecture_guards.sh)"),
                        .init(id: "done", text: "✓ Bash"),
                    ],
                    thinkingTail: "已检查跨包依赖，接下来核对工程守卫结果。",
                    textTail: agentLog,
                    finalResult: "依赖关系符合架构约束，工程与架构守卫全部通过。"
                )
            ),
        ]
    }

    /// Updates a session's SDK background tasks in DemoHub and broadcasts a `background_tasks_updated` WS frame.
    public func setBackgroundTasks(
        _ tasks: [SessionBackgroundTask],
        workspaceJid: String,
        sessionId: String,
        outputsByTaskId: [String: BackgroundTaskOutputTail] = [:]
    ) {
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        lock.withLock {
            state.backgroundTasksBySessionKey[key] = tasks
            for (taskId, tail) in outputsByTaskId {
                state.backgroundTaskOutputsByKey["\(key)::\(taskId)"] = tail
            }
        }
        if let encodedTasks = try? JSONEncoder().encode(tasks),
           let jsonTasks = try? JSONSerialization.jsonObject(with: encodedTasks) {
            broadcastWSFrame([
                "type": "background_tasks_updated",
                "chatJid": workspaceJid,
                "agentId": sessionId,
                "tasks": jsonTasks,
            ])
        }
    }

    func handleBackgroundTasksSubroute(
        method: String,
        jid: String,
        agentId: String,
        tail: [String],
        url: URL
    ) -> (Data, HTTPURLResponse) {
        guard method == "GET" else {
            return jsonError(url, status: 405, message: "Method not allowed")
        }
        let sessionExists: (workspace: WorkspaceGroup?, hasSession: Bool) = lock.withLock {
            let ws = state.workspaces.first(where: { $0.jid == jid })
            let hasSession = (state.sessionsByWorkspace[jid] ?? []).contains(where: { $0.id == agentId })
            return (ws, hasSession)
        }
        guard let ws = sessionExists.workspace else {
            return jsonError(url, status: 404, message: "Group not found")
        }
        guard sessionExists.hasSession else {
            return jsonError(url, status: 404, message: "Session not found")
        }
        let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: agentId)

        if tail.isEmpty {
            let tasks = lock.withLock { state.backgroundTasksBySessionKey[key] ?? [] }
            return encodableOK(url, DemoBackgroundTasksEnvelope(tasks: tasks))
        }

        if tail.count == 2, tail[1] == "output" {
            let taskId = tail[0]
            let (task, output) = lock.withLock {
                (state.backgroundTasksBySessionKey[key]?.first { $0.id == taskId },
                 state.backgroundTaskOutputsByKey["\(key)::\(taskId)"])
            }
            guard let task else {
                return jsonError(url, status: 404, message: "Background task not found")
            }
            let supportsLive = task.hasLiveOutput || task.isSubagentTask
                || output?.liveSource == .sdkControl || output?.subagentTrace != nil
            if let output, ws.executionMode != "container" || supportsLive {
                return encodableOK(url, output)
            }
            if supportsLive {
                return encodableOK(url, BackgroundTaskOutputTail(text: "", waiting: task.status.isRunning))
            }
            return jsonError(url, status: 404, message: "Background task output not available")
        }

        return jsonError(url, status: 404, message: "Background tasks route not found")
    }

    func clearBackgroundTasksForWorkspaceLocked(jid: String) {
        state.backgroundTasksBySessionKey = state.backgroundTasksBySessionKey.filter {
            SessionAddress.split($0.key).workspaceJid != jid
        }
        state.backgroundTaskOutputsByKey = state.backgroundTaskOutputsByKey.filter {
            !$0.key.hasPrefix("\(jid)#agent:")
        }
    }

    func clearBackgroundTasksForSessionLocked(key: String) {
        state.backgroundTasksBySessionKey.removeValue(forKey: key)
        state.backgroundTaskOutputsByKey = state.backgroundTaskOutputsByKey.filter {
            !$0.key.hasPrefix("\(key)::")
        }
    }

    func broadcastWorkItemUpdate(_ updated: WorkItem) {
        if let data = try? JSONEncoder().encode(updated),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var frame: [String: Any] = ["type": "work_item_updated", "item": dict]
            if let jid = updated.workspaceJid { frame["workspaceJid"] = jid }
            broadcastWSFrame(frame)
        }
    }

    static func defaultWorkItemEventsByID() -> [String: [WorkItemEvent]] {
        let events: [WorkItemEvent] = [
            .init(id: 1, workItemId: "wi-1", kind: "report", state: "ready",
                  text: "构建验证通过，等待批准。", createdAt: "2026-12-05T11:25:00Z"),
            .init(id: 2, workItemId: "wi-2", kind: "ack",
                  text: "收到 MCP 诊断接口同步任务。", createdAt: "2026-12-05T11:20:00Z"),
            .init(id: 3, workItemId: "wi-2", kind: "input",
                  text: "请同时核对 iOS 字段映射。", createdAt: "2026-12-05T11:23:00Z"),
            .init(id: 4, workItemId: "wi-2", kind: "report", state: "progress",
                  text: "已获取接口响应，正在核对模型。", createdAt: "2026-12-05T11:28:00Z"),
            .init(id: 5, workItemId: "wi-3", kind: "report", state: "ready",
                  text: "用量报表已归档。", createdAt: "2026-12-05T10:15:00Z"),
            .init(id: 6, workItemId: "wi-4", kind: "report", state: "waiting",
                  text: "请确认低电量模式下的高亮策略。", createdAt: "2026-12-05T11:20:00Z"),
        ]
        return Dictionary(grouping: events, by: \.workItemId)
    }

    func handleWorkItemFollowupRoute(id: String, url: URL, body: [String: Any]?) -> (Data, HTTPURLResponse) {
        let text = (body?["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let steer = (body?["steer"] as? Bool) ?? true
        var updated: WorkItem?
        let response = lock.withLock {
            guard let index = state.workItems.firstIndex(where: { $0.id == id }) else {
                return jsonError(url, status: 404, message: "Work item not found")
            }
            let old = state.workItems[index]
            guard old.isDelegated else { return jsonError(url, status: 400, message: "仅支持对派发任务跟进") }
            guard !WorkItemPolicy.isEnded(old) else { return jsonError(url, status: 409, message: "工作项已经结束") }
            guard !text.isEmpty else { return jsonError(url, status: 400, message: "跟进内容不能为空") }
            guard text.count <= WorkItemPreviewPolicy.maxFollowupCharacters else {
                return jsonError(url, status: 400, message: "跟进内容不能超过 4000 字")
            }
            let now = isoNow()
            let item = WorkItem(
                id: id, title: old.title, status: old.status, workspaceName: old.workspaceName,
                summary: old.summary, updatedAt: now, workspaceJid: old.workspaceJid, agentId: old.agentId,
                stage: "working", attention: nil, origin: old.origin, originAgentId: old.originAgentId,
                endedAt: old.endedAt, seq: old.seq, lastEvidence: old.lastEvidence,
                evidenceStatus: old.evidenceStatus, artifacts: old.artifacts, originSessionName: old.originSessionName,
                model: old.model, effort: old.effort, delegationDepth: old.delegationDepth,
                lastReport: old.lastReport == "blocked" ? "progress" : old.lastReport,
                outcome: old.outcome, createdAt: old.createdAt
            )
            state.workItems[index] = item
            updated = item
            let nextId = (state.workItemEventsByID.values.joined().map(\.id).max() ?? 0) + 1
            state.workItemEventsByID[id, default: []].append(
                WorkItemEvent(id: nextId, workItemId: id, kind: "input", text: text, createdAt: now)
            )
            return encodableOK(url, WorkItemFollowupResponse(item: item, delivery: steer ? .steered : .queued))
        }
        if let updated { broadcastWorkItemUpdate(updated) }
        return response
    }
}
