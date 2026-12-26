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

        let output = try await client.fetchBackgroundTaskOutput(
            workspaceJid: "web:home",
            sessionId: "main",
            taskId: runningBash.id
        )
        #expect(output != nil)
        #expect(output?.text.isEmpty == false)
        #expect(output?.binary == false)

        // Container-mode workspace degrades output tail to nil (404)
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
}
