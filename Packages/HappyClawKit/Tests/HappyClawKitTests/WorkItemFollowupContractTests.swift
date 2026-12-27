import Foundation
import Testing
@testable import HappyClawKit

@Suite("Work item follow-up and timeline contracts")
struct WorkItemFollowupContractTests {
    private func client(_ transport: StubHTTPTransport) throws -> HappyClawAPIClient {
        let baseURL = try #require(URL(string: "https://claw.example"))
        return HappyClawAPIClient(baseURL: baseURL, sessionToken: "fixture", transport: transport)
    }

    @Test(arguments: [true, false])
    func postFollowup(steer: Bool) async throws {
        let transport = StubHTTPTransport { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path(percentEncoded: true) == "/api/work-items/a%2Fb/followup")
            let data = try #require(request.httpBody)
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["message"] as? String == "继续")
            #expect(body["steer"] as? Bool == steer)
            let delivery = steer ? "steered" : "queued"
            return StubHTTPTransport.response(
                for: request,
                body: #"{"item":{"id":"a/b","title":"T","status":"open"},"delivery":"\#(delivery)"}"#
            )
        }
        let api = try client(transport)
        let response: WorkItemFollowupResponse
        if steer {
            response = try await api.followupWorkItem(id: "a/b", message: " 继续\n")
        } else {
            response = try await api.followupWorkItem(id: "a/b", message: "\t继续 ", steer: false)
        }
        #expect(response.item.id == "a/b")
        #expect(response.delivery == (steer ? .steered : .queued))
    }

    @Test func deliveryVariants() throws {
        let variants: [(String, WorkItemFollowupDelivery)] = [
            (" STEERED ", .steered), ("started", .started), ("queued", .queued),
            ("waiting", .waiting), ("future", .unknown("future"))
        ]
        for (raw, expected) in variants {
            let data = try JSONEncoder().encode(raw)
            #expect(try JSONDecoder().decode(WorkItemFollowupDelivery.self, from: data) == expected)
        }
        let legacy = Data(#"{"item":{"id":"i","title":"T","status":"open"}}"#.utf8)
        #expect(try JSONDecoder().decode(WorkItemFollowupResponse.self, from: legacy).delivery == .queued)
    }

    @Test func unsupportedRouteAndMissingResource() async throws {
        for (status, message, unsupported) in [
            (404, "Not found", true), (405, "Method not allowed", true), (501, "Not implemented", true),
            (404, "工作项不存在", false), (404, "Work item not found", false)
        ] {
            let api = try client(StubHTTPTransport { request in
                StubHTTPTransport.response(for: request, status: status, body: #"{"error":"\#(message)"}"#)
            })
            do {
                _ = try await api.followupWorkItem(id: "wi", message: "继续")
                Issue.record("Expected an HTTP error")
            } catch let error as HappyClawAPIError {
                #expect(error.statusCode == status)
                #expect(HappyClawAPIClient.isWorkItemFollowupUnsupported(error) == unsupported)
                #expect(error.localizedDescription == (unsupported ? HappyClawAPIClient.workItemFollowupUnsupportedMessage : message))
                if unsupported { #expect(error.code == HappyClawErrorCode.endpointNotFound.rawValue) }
            }
        }
    }

    @Test func emptyMessageSkipsTransport() async throws {
        let api = try client(StubHTTPTransport { _ in
            Issue.record("Invalid input reached transport")
            throw URLError(.badURL)
        })
        do {
            _ = try await api.followupWorkItem(id: "wi", message: " \n\t")
            Issue.record("Expected validation failure")
        } catch HappyClawAPIError.validationFailed(let message) {
            #expect(message == "跟进内容不能为空")
        }
    }

    @Test func timelineAndLegacyKeys() throws {
        let data = try ServerFixture.payloadData("work-item.detail.full.json")
        let full = try JSONDecoder().decode(WorkItemDetailPayload.self, from: data)
        #expect(full.events.map(\.id) == [101])
        #expect(full.events.first?.state == "ready")
        #expect(full.item.createdAt == "2026-12-26T00:10:00.000Z")
        let legacy = """
        {"item":{"id":"i","title":"T","status":"open","created_at":"yesterday"},
         "events":[{"id":7.0,"work_item_id":"i","kind":"input","created_at":"today"},
                   {"id":7.9,"work_item_id":"i","kind":"report","text":"corrupt fractional","created_at":"bad"},
                   {"bad":true},{"id":7,"workItemId":"i","kind":"report","trigger_message_id":"m","createdAt":"later"},
                   {"id":3,"work_item_id":"i","kind":"ack","created_at":"earlier"}]}
        """
        let detail = try JSONDecoder().decode(WorkItemDetailPayload.self, from: Data(legacy.utf8))
        #expect(detail.events.map(\.id) == [7, 3])
        #expect(detail.events.first?.kind == "report")
        #expect(detail.events.first?.createdAt == "later")
        #expect(detail.events.first?.text == "")
        #expect(detail.events.first?.triggerMessageId == "m")
        #expect(detail.events.last?.workItemId == "i")
        #expect(detail.events.last?.createdAt == "earlier")
        #expect(detail.item.createdAt == "yesterday")
        let encoded = try JSONEncoder().encode(detail)
        let json = String(decoding: encoded, as: UTF8.self)
        #expect(!json.contains("created_at"))
        #expect(json.contains("workItemId"))
        #expect(json.contains("triggerMessageId"))
        #expect(try JSONDecoder().decode(WorkItemDetailPayload.self, from: encoded) == detail)
        let sparse = WorkItem(id: "i", title: "T", status: "open")
        #expect(sparse.preservingExecutionMetadata(from: detail.item).createdAt == "yesterday")
    }

    @Test func taskTitles() {
        for type in ["mcp_task", "mcp_tool", " MCP_Custom\n", "local_bash", "local_agent"] {
            let task = SessionBackgroundTask(
                id: "t", taskType: type, title: " ", status: .running, startedAt: 1, updatedAt: 2
            )
            #expect(task.isMCPTask == !type.hasPrefix("local"))
            if task.isMCPTask { #expect(task.resolvedTitle == "后台 MCP 任务") }
        }
        for (type, title) in [
            ("local_bash", "后台命令"), ("monitor", "监视器"), ("monitor_tool", "监视器"),
            ("remote_agent", "后台子代理"), ("local_agent", "后台子代理"), ("in_process_teammate", "后台子代理"),
            ("local_workflow", "工作流"), ("other", "后台任务")
        ] {
            #expect(SessionBackgroundTask.defaultTitle(for: type) == title)
        }
        for title in [" ", "Task", "后台命令", "后台任务", "后台子代理", "后台 MCP 任务", "监视器"] {
            #expect(SessionBackgroundTask.isReplaceableDefaultTitle(title))
        }
        #expect(!SessionBackgroundTask.isReplaceableDefaultTitle("同步索引"))
    }
}
