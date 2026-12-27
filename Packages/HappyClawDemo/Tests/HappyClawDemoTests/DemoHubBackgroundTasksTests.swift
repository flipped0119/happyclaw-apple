import Foundation
import Testing
import HappyClawKit
@testable import HappyClawDemo

@Suite("DemoHub Background Tasks Routes", .timeLimit(.minutes(1)))
struct DemoHubBackgroundTasksTests {
    @Test("DemoHub serves running local_bash task, log tail output, and container 404 fallback")
    func demoHubBackgroundTasksRoutes() async throws {
        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0))
        let client = HappyClawAPIClient(baseURL: DemoHub.baseURL, sessionToken: DemoHub.sessionToken, transport: hub)

        let tasks = try await client.listBackgroundTasks(workspaceJid: "web:home", sessionId: "main")
        #expect(tasks.count >= 2)
        let runningBash = try #require(tasks.first(where: { $0.taskType == "local_bash" && $0.status == .running }))
        #expect(runningBash.hasOutputFile)
        #expect(runningBash.hasLiveOutput)
        let agent = try #require(tasks.first { $0.isSubagentTask })
        #expect(agent.status == .completed)
        #expect(agent.subagentType == "Explore")
        #expect(agent.hasSubagentTrace)
        let activity = try await client.fetchBackgroundTaskOutput(workspaceJid: "web:home", sessionId: "main", taskId: agent.id)
        let trace = try #require(activity?.subagentTrace)
        #expect(!trace.recentTools.isEmpty)
        #expect(!trace.thinkingTail.isEmpty)
        #expect(!trace.textTail.isEmpty)
        #expect(trace.finalResult?.isEmpty == false)

        let output = try await client.fetchBackgroundTaskOutput(
            workspaceJid: "web:home",
            sessionId: "main",
            taskId: runningBash.id
        )
        #expect(output != nil)
        #expect(output?.text.isEmpty == false)
        #expect(output?.binary == false)

        #expect(output?.liveSource == .sdkControl)

        // An ID from another workspace must not expose its output.
        let containerOutput = try await client.fetchBackgroundTaskOutput(
            workspaceJid: "feishu:oc_ops_daily",
            sessionId: "main",
            taskId: runningBash.id
        )
        #expect(containerOutput == nil)

        // Unknown task id degrades output tail to nil (404)
        let missingOutput = try await client.fetchBackgroundTaskOutput(
            workspaceJid: "web:home",
            sessionId: "main",
            taskId: "does-not-exist"
        )
        #expect(missingOutput == nil)
    }

    @Test("Container output serves live and trace sources while rejecting host-only files")
    func containerSources() async throws {
        let hub = DemoHub(configuration: .init(replyStepDelayMs: 0))
        let client = HappyClawAPIClient(baseURL: DemoHub.baseURL, sessionToken: DemoHub.sessionToken, transport: hub)
        let jid = "feishu:oc_ops_daily"
        let tasks = ["file", "sdk", "trace", "live", "agent", "waiting"].map { id in
            SessionBackgroundTask(
                id: id, taskType: id == "agent" ? "local_agent" : "local_bash", title: id,
                status: .running, startedAt: 1, updatedAt: 2, hasOutputFile: id == "file",
                hasLiveOutput: id == "live" || id == "waiting"
            )
        }
        hub.setBackgroundTasks(tasks, workspaceJid: jid, sessionId: "main", outputsByTaskId: [
            "file": .init(text: "host", liveSource: .file),
            "sdk": .init(text: "sdk", liveSource: .sdkControl),
            "trace": .init(text: "trace", subagentTrace: .init(textTail: "body")),
            "live": .init(text: "live"),
            "agent": .init(text: "agent"),
        ])
        for task in tasks {
            let tail = try await client.fetchBackgroundTaskOutput(workspaceJid: jid, sessionId: "main", taskId: task.id)
            switch task.id {
            case "file": #expect(tail == nil)
            case "waiting": #expect(tail?.waiting == true)
            default: #expect(tail?.text == task.id)
            }
        }
    }
}
