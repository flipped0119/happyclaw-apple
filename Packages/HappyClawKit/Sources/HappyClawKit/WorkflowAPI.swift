import Foundation

public extension HappyClawAPIClient {
    func cancelAutomationRun(id: String, runId: String) async throws {
        let _: EmptyJSON = try await request("POST", path: "/api/automations/\(encodePathSegment(id))/runs/\(encodePathSegment(runId))/cancel")
    }
    func fetchWorkspaceWorkItems(
        workspaceJid: String,
        status: String? = nil,
        limit: Int? = nil,
        forceFresh: Bool = false
    ) async throws -> [WorkItem] {
        struct Envelope: Decodable { let items: ResilientArray<WorkItem>? }
        var queryItems: [URLQueryItem] = []
        if let status, !status.isEmpty {
            queryItems.append(URLQueryItem(name: "status", value: status))
        }
        if let limit {
            queryItems.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        let env: Envelope = try await request(
            "GET",
            path: "/api/workspaces/\(encodePathSegment(workspaceJid))/work-items",
            queryItems: queryItems,
            extraHeaders: forceFresh ? ["Cache-Control": "no-cache"] : [:]
        )
        env.items?.logDroppedIfNeeded(context: "GET /api/workspaces/\(workspaceJid)/work-items")
        return env.items?.elements ?? []
    }
    func fetchWorkItem(id: String) async throws -> WorkItem {
        try await fetchWorkItemDetail(id: id, includeMessages: false).item
    }
    func fetchWorkItemDetail(
        id: String,
        includeMessages: Bool = true,
        messageLimit: Int = 10,
        forceFresh: Bool = false
    ) async throws -> WorkItemDetailPayload {
        var queryItems: [URLQueryItem] = []
        if includeMessages {
            let clamped = min(max(messageLimit, 1), 30)
            queryItems.append(URLQueryItem(name: "includeMessages", value: "1"))
            queryItems.append(URLQueryItem(name: "messageLimit", value: String(clamped)))
        }
        return try await request(
            "GET",
            path: "/api/work-items/\(encodePathSegment(id))",
            queryItems: queryItems,
            extraHeaders: forceFresh ? ["Cache-Control": "no-cache"] : [:]
        )
    }
    func actOnWorkItem(id: String, approve: Bool) async throws -> WorkItem {
        struct Envelope: Decodable { let item: WorkItem }
        let env: Envelope = try await request("POST", path: "/api/work-items/\(encodePathSegment(id))/\(approve ? "approve" : "stop")")
        return env.item
    }
    func deleteMessage(chatJid: String, messageId: String) async throws {
        let _: EmptyJSON = try await request("DELETE", path: "/api/groups/\(encodePathSegment(chatJid))/messages/\(encodePathSegment(messageId))")
    }
    func fetchMemoryItem(workspaceJid: String, itemId: String) async throws -> WorkspaceMemoryItem {
        struct Envelope: Decodable { let item: WorkspaceMemoryItem }
        let env: Envelope = try await request("GET", path: "/api/memory/workspaces/\(encodePathSegment(workspaceJid))/items/\(encodePathSegment(itemId))")
        return env.item
    }
    func fetchMemoryVersions(workspaceJid: String, itemId: String, cursor: String? = nil) async throws -> MemoryVersionPage {
        return try await request("GET", path: "/api/memory/workspaces/\(encodePathSegment(workspaceJid))/items/\(encodePathSegment(itemId))/versions", queryItems: cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
    }
}

public enum WorkItemNotificationActionKind: String, Codable, Sendable, Equatable {
    case approve
    case stop
}

/// Request body for `POST /api/work-items/:id/notification-action` (RFC-0002 §2.2).
public struct WorkItemNotificationActionRequest: Codable, Sendable, Equatable {
    public let action: WorkItemNotificationActionKind
    public let expectedVersion: Int
    public let deviceId: String
    public let bindingId: String
    public let accountHash: String
    public let approvalToken: String

    public init(
        action: WorkItemNotificationActionKind,
        expectedVersion: Int,
        deviceId: String,
        bindingId: String,
        accountHash: String,
        approvalToken: String
    ) {
        self.action = action
        self.expectedVersion = expectedVersion
        self.deviceId = deviceId
        self.bindingId = bindingId
        self.accountHash = accountHash
        self.approvalToken = approvalToken
    }

    enum CodingKeys: String, CodingKey {
        case action
        case expectedVersion = "expected_version"
        case deviceId = "device_id"
        case bindingId = "binding_id"
        case accountHash = "account_hash"
        case approvalToken = "approval_token"
    }
}

public struct WorkItemNotificationActionResponse: Codable, Sendable, Equatable {
    public let success: Bool
    public let item: WorkItem?
    public let code: String?

    public init(success: Bool, item: WorkItem? = nil, code: String? = nil) {
        self.success = success
        self.item = item
        self.code = code
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = (try? c.decode(Bool.self, forKey: .success)) ?? false
        item = try? c.decodeIfPresent(WorkItem.self, forKey: .item)
        code = try? c.decodeIfPresent(String.self, forKey: .code)
    }
}

public extension HappyClawAPIClient {
    func actOnWorkItemFromNotification(
        id: String,
        request body: WorkItemNotificationActionRequest
    ) async throws -> WorkItemNotificationActionResponse {
        try await request(
            "POST",
            path: "/api/work-items/\(encodePathSegment(id))/notification-action",
            body: body
        )
    }

    func markAutomationRunsRead(id: String, runIds: [String]) async throws {
        struct Body: Encodable { let runIds: [String] }
        let _: EmptyJSON = try await request("POST", path: "/api/automations/\(encodePathSegment(id))/runs/read", body: Body(runIds: runIds))
    }
}
