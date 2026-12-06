import Foundation

public extension HappyClawAPIClient {
    func saveAutomation(_ draft: AutomationDraft, id: String? = nil, expectedRevision: Int? = nil) async throws -> AutomationItem {
        struct Patch: Encodable {
            let name: String
            let prompt: String?
            let schedule: AutomationSchedule
            let sessionMode: String
            let targetSessionJid: String?
            let silentWhenIdle: Bool
            let stopWhen: String?
            let endAt: String?
            let expectedRevision: Int
            // Null explicitly clears optional fields; absent prompt preserves script execution.
            enum CodingKeys: String, CodingKey { case name, prompt, schedule, sessionMode, targetSessionJid, silentWhenIdle, stopWhen, endAt, expectedRevision }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(name, forKey: .name); try c.encodeIfPresent(prompt, forKey: .prompt)
                try c.encode(schedule, forKey: .schedule); try c.encode(sessionMode, forKey: .sessionMode)
                try c.encode(targetSessionJid, forKey: .targetSessionJid); try c.encode(silentWhenIdle, forKey: .silentWhenIdle)
                try c.encode(stopWhen, forKey: .stopWhen); try c.encode(endAt, forKey: .endAt)
                try c.encode(expectedRevision, forKey: .expectedRevision)
            }
        }
        struct Envelope: Decodable { let automation: AutomationItem }
        let env: Envelope
        if let id {
            guard let expectedRevision, expectedRevision > 0 else { throw HappyClawAPIError.decodingError("缺少任务版本，请刷新后重试") }
            env = try await request("PATCH", path: "/api/automations/\(encodePathSegment(id))", body: Patch(name: draft.name, prompt: draft.prompt, schedule: draft.schedule, sessionMode: draft.sessionMode, targetSessionJid: draft.targetSessionJid, silentWhenIdle: draft.silentWhenIdle, stopWhen: draft.stopWhen, endAt: draft.endAt, expectedRevision: expectedRevision))
        } else {
            env = try await request("POST", path: "/api/automations", body: draft)
        }
        return env.automation
    }
    func deleteAutomation(id: String) async throws {
        let _: EmptyJSON = try await request("DELETE", path: "/api/automations/\(encodePathSegment(id))", queryItems: [URLQueryItem(name: "sessions", value: "keep")])
    }
    func cancelAutomationRun(id: String, runId: String) async throws {
        let _: EmptyJSON = try await request("POST", path: "/api/automations/\(encodePathSegment(id))/runs/\(encodePathSegment(runId))/cancel")
    }
    func fetchWorkspaceWorkItems(
        workspaceJid: String,
        status: String? = nil,
        limit: Int? = nil
    ) async throws -> [WorkItem] {
        struct Envelope: Decodable { let items: [WorkItem]? }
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
            queryItems: queryItems
        )
        return env.items ?? []
    }
    func fetchWorkItem(id: String) async throws -> WorkItem {
        struct Envelope: Decodable { let item: WorkItem }
        let env: Envelope = try await request("GET", path: "/api/work-items/\(encodePathSegment(id))")
        return env.item
    }
    func actOnWorkItem(id: String, approve: Bool) async throws -> WorkItem {
        struct Envelope: Decodable { let item: WorkItem }
        let env: Envelope = try await request("POST", path: "/api/work-items/\(encodePathSegment(id))/\(approve ? "approve" : "stop")")
        return env.item
    }
    func deleteMessage(chatJid: String, messageId: String) async throws {
        let _: EmptyJSON = try await request("DELETE", path: "/api/groups/\(encodePathSegment(chatJid))/messages/\(encodePathSegment(messageId))")
    }
    func bindAgentProfile(workspaceJid: String, profileId: String) async throws {
        struct Body: Encodable { let agent_profile_id: String }
        let _: EmptyJSON = try await request("PATCH", path: "/api/groups/\(encodePathSegment(workspaceJid))/agent-profile", body: Body(agent_profile_id: profileId))
    }
    func browseHostDirectories(path: String? = nil, purpose: String? = "mount") async throws -> HostDirectoryListing {
        var query: [URLQueryItem] = []
        if let purpose, !purpose.isEmpty { query.append(URLQueryItem(name: "purpose", value: purpose)) }
        if let path { query.append(URLQueryItem(name: "path", value: path)) }
        return try await request("GET", path: "/api/browse/directories", queryItems: query)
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

public extension HappyClawAPIClient {
    func markAutomationRunsRead(id: String, runIds: [String]) async throws {
        struct Body: Encodable { let runIds: [String] }
        let _: EmptyJSON = try await request("POST", path: "/api/automations/\(encodePathSegment(id))/runs/read", body: Body(runIds: runIds))
    }
}
