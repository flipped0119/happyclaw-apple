import Foundation
import HappyClawKit

private struct DemoBackgroundTasksEnvelope: Encodable {
    let tasks: [SessionBackgroundTask]
}

extension DemoHub {
    static let demoHomeSessionKey = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "main")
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
}
