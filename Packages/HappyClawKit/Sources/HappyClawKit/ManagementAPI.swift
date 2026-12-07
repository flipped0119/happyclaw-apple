import Foundation

public extension HappyClawAPIClient {
    func agentManagementContext() async throws -> HCJSON {
        try await request("GET", path: "/api/agent-profiles")
    }
    func saveAgentProfile(_ draft: AgentProfileDraft, id: String? = nil) async throws -> AgentProfile {
        struct Envelope: Decodable { let profile: AgentProfile }
        let result: Envelope = try await request(id == nil ? "POST" : "PATCH",
            path: "/api/agent-profiles" + (id.map { "/" + encodePathSegment($0) } ?? ""), body: draft)
        return result.profile
    }
    func duplicateAgentProfile(id: String) async throws -> AgentProfile {
        struct Envelope: Decodable { let profile: AgentProfile }
        let result: Envelope = try await request("POST", path: "/api/agent-profiles/\(encodePathSegment(id))/duplicate")
        return result.profile
    }
    func deleteAgentProfile(id: String) async throws {
        let _: HCJSON = try await request("DELETE", path: "/api/agent-profiles/\(encodePathSegment(id))")
    }
    func generateAgentPrompts(description: String) async throws -> HCJSON {
        let result: HCJSON = try await request("POST", path: "/api/agent-profiles/generate", body: HCJSON.strings(["description": description]))
        return result["draft"]
    }
    func refineAgentPrompts(id: String, message: String, draft: AgentProfileDraft) async throws -> HCJSON {
        let prompts: HCJSON = .strings(["identity_prompt": draft.identity_prompt, "soul_prompt": draft.soul_prompt,
            "agents_prompt": draft.agents_prompt, "tools_prompt": draft.tools_prompt])
        let result: HCJSON = try await request("POST", path: "/api/agent-profiles/\(encodePathSegment(id))/refine-prompt",
            body: HCJSON.object(["message": .string(message), "current_prompts": prompts]))
        return result["refinement"]
    }
    func searchSkills(query: String) async throws -> [SkillSearchResult] {
        struct Envelope: Decodable { let results: [SkillSearchResult] }
        let result: Envelope = try await request("GET", path: "/api/skills/search", queryItems: [.init(name: "q", value: query)])
        return result.results
    }
    func skillDetail(id: String, source: String? = nil) async throws -> HCJSON {
        let result: HCJSON = try await request("GET", path: "/api/skills/\(encodePathSegment(id))", queryItems: source.map { [.init(name: "source", value: $0)] } ?? [])
        return result["skill"]
    }
    func searchedSkillDetail(_ item: SkillSearchResult) async throws -> HCJSON {
        let result: HCJSON = try await request("GET", path: "/api/skills/search/detail", queryItems: [
            .init(name: "source", value: item.source), .init(name: "skillId", value: item.skillId), .init(name: "url", value: item.url)])
        return result["detail"]
    }
    func installSkill(package: String, workspace: String? = nil) async throws {
        let path = workspace.map { "/api/groups/\(encodePathSegment($0))/workspace-config/skills/install" } ?? "/api/skills/install"
        let _: HCJSON = try await request("POST", path: path, body: HCJSON.strings(["package": package]))
    }
    func importGitSkills(url: String, ref: String, subdirectory: String) async throws {
        let _: HCJSON = try await request("POST", path: "/api/skills/import/git", body: HCJSON.strings(["url": url, "ref": ref, "subdirectory": subdirectory]))
    }
    func deleteSkill(id: String, workspace: String? = nil) async throws {
        let path = workspace.map { "/api/groups/\(encodePathSegment($0))/workspace-config/skills" } ?? "/api/skills"
        let _: HCJSON = try await request("DELETE", path: path + "/" + encodePathSegment(id))
    }
    func workspaceSkills(jid: String) async throws -> [SkillItem] {
        struct Envelope: Decodable { let skills: [SkillItem] }
        let result: Envelope = try await request("GET", path: "/api/groups/\(encodePathSegment(jid))/workspace-config/skills")
        return result.skills
    }
    func toggleWorkspaceSkill(jid: String, id: String, enabled: Bool) async throws {
        let _: HCJSON = try await request("PATCH", path: "/api/groups/\(encodePathSegment(jid))/workspace-config/skills/\(encodePathSegment(id))", body: HCJSON.object(["enabled": .bool(enabled)]))
    }
    func managedMCPServers(workspace: String? = nil) async throws -> [ManagedMCP] {
        struct Envelope: Decodable { let servers: [ManagedMCP] }
        let path = workspace.map { "/api/groups/\(encodePathSegment($0))/workspace-config/mcp-servers" } ?? "/api/mcp-servers"
        let result: Envelope = try await request("GET", path: path)
        return result.servers
    }
    func saveMCP(_ body: HCJSON, id: String? = nil, source: String = "user", workspace: String? = nil) async throws {
        let base = workspace.map { "/api/groups/\(encodePathSegment($0))/workspace-config/mcp-servers" } ?? "/api/mcp-servers"
        let _: HCJSON = try await request(id == nil ? "POST" : "PATCH", path: base + (id.map { "/" + encodePathSegment($0) } ?? ""),
            queryItems: workspace == nil && id != nil ? [.init(name: "source", value: source)] : [], body: body)
    }
    func deleteMCP(id: String, source: String = "user", workspace: String? = nil) async throws {
        let base = workspace.map { "/api/groups/\(encodePathSegment($0))/workspace-config/mcp-servers" } ?? "/api/mcp-servers"
        let _: HCJSON = try await request("DELETE", path: base + "/" + encodePathSegment(id), queryItems: workspace == nil ? [.init(name: "source", value: source)] : [])
    }
    func pluginCatalog() async throws -> HCJSON { try await request("GET", path: "/api/plugins/catalog") }
    func setPluginEnabled(id: String, enabled: Bool) async throws {
        let _: HCJSON = try await request("PATCH", path: "/api/plugins/enabled/\(encodePathSegment(id))", body: HCJSON.object(["enabled": .bool(enabled)]))
    }
    func workspaceEnvironment(jid: String) async throws -> HCJSON {
        try await request("GET", path: "/api/groups/\(encodePathSegment(jid))/env")
    }
    /// Only customEnv is replaced; omitted provider tokens are preserved by the backend.
    func saveWorkspaceEnvironment(jid: String, values: [String: String]) async throws {
        let _: HCJSON = try await request("PUT", path: "/api/groups/\(encodePathSegment(jid))/env", body: HCJSON.object(["customEnv": .strings(values)]))
    }
    func workspaceMCPSelection(jid: String) async throws -> HCJSON {
        try await request("GET", path: "/api/groups/\(encodePathSegment(jid))/mcp")
    }
    func saveWorkspaceMCPSelection(jid: String, mode: String, ids: [String]) async throws {
        let _: HCJSON = try await request("PUT", path: "/api/groups/\(encodePathSegment(jid))/mcp", body: HCJSON.object(["mcp_mode": .string(mode), "selected_mcps": .array(ids.map(HCJSON.string))]))
    }
    func channelAccount(id: String) async throws -> HCJSON {
        let result: HCJSON = try await request("GET", path: "/api/channel-accounts/\(encodePathSegment(id))")
        return result["account"]
    }
    func createChannelAccount(
        provider: String,
        name: String,
        credentials: [String: String],
        enabled: Bool? = nil,
        isDefault: Bool? = nil,
        defaultWorkspaceJid: String? = nil
    ) async throws {
        var fields: [String: HCJSON] = [
            "provider": .string(provider),
            "name": .string(name),
            "credentials": .strings(credentials)
        ]
        if let enabled { fields["enabled"] = .bool(enabled) }
        if let isDefault { fields["is_default"] = .bool(isDefault) }
        if let defaultWorkspaceJid, !defaultWorkspaceJid.isEmpty {
            fields["default_workspace_jid"] = .string(defaultWorkspaceJid)
        }
        let _: HCJSON = try await request("POST", path: "/api/channel-accounts", body: HCJSON.object(fields))
    }
    func channelAction(id: String, action: ChannelAction, code: String = "") async throws -> HCJSON {
        let method = action == .status ? "GET" : action == .delete ? "DELETE" : "POST"
        let path = "/api/channel-accounts/\(encodePathSegment(id))" + action.rawValue
        if action == .verify {
            return try await request(method, path: path, body: HCJSON.strings(["verifyCode": code]))
        }
        return try await request(method, path: path)
    }
    func updateProfile(displayName: String, emoji: String, useEmoji: Bool = false) async throws {
        var fields: [String: HCJSON] = ["display_name": .string(displayName), "avatar_emoji": .string(emoji)]
        if useEmoji { fields["avatar_url"] = .null }
        let _: HCJSON = try await request("PUT", path: "/api/auth/profile", body: HCJSON.object(fields))
    }
    func changePassword(current: String, new: String) async throws -> String {
        let (_, http): (HCJSON, HTTPURLResponse) = try await requestWithResponse("PUT", path: "/api/auth/password", body: HCJSON.strings(["current_password": current, "new_password": new]))
        guard let token = Self.extractSessionCookieToken(from: http, url: baseURL) else { throw HappyClawAPIError.missingSessionToken }
        setSessionToken(token)
        return token
    }
    func securityState(_ resource: SecurityResource) async throws -> HCJSON {
        try await request("GET", path: "/api/auth/" + resource.rawValue)
    }
    func setupTwoFactor() async throws -> HCJSON { try await request("POST", path: "/api/auth/2fa/setup") }
    func setTwoFactor(enabled: Bool, password: String, code: String) async throws -> HCJSON {
        try await request("POST", path: "/api/auth/2fa/" + (enabled ? "enable" : "disable"), body: HCJSON.strings(["password": password, "code": code]))
    }
    func deletePasskey(id: String, password: String) async throws {
        let _: HCJSON = try await request("POST", path: "/api/auth/passkeys/\(encodePathSegment(id))/delete", body: HCJSON.strings(["password": password]))
    }
    func revokeLoginSession(id: String) async throws {
        let _: HCJSON = try await request("DELETE", path: "/api/auth/sessions/\(encodePathSegment(id))")
    }
    func usageRecords(query: UsageQuery, page: Int) async throws -> UsageRecordsPage {
        try await request("GET", path: "/api/usage/records", queryItems: query.queryItems + [.init(name: "page", value: String(page)), .init(name: "pageSize", value: "50")])
    }
    func usageFilters(query: UsageQuery) async throws -> HCJSON {
        try await request("GET", path: "/api/usage/filters", queryItems: query.queryItems)
    }
}
public enum SecurityResource: String, Sendable { case twoFactor = "2fa", passkeys, sessions }
public enum ChannelAction: String, Sendable {
    case test = "/test", pair = "/pairing-code", toggle = "/toggle", delete = ""
    case onboard = "/onboarding", status = "/onboarding/status", verify = "/onboarding/verify"
    case disconnect = "/disconnect", logout = "/logout"
}

public extension HappyClawAPIClient {
    func importSkillArchive(_ data: Data, filename: String) async throws {
        let name = (filename as NSString).lastPathComponent
        guard (name as NSString).pathExtension.lowercased() == "zip",
              !name.contains("\r"), !name.contains("\n"), !name.contains("\""), !name.contains("\\") else {
            throw HappyClawAPIError.decodingError("请选择 .zip 格式的技能归档")
        }
        let boundary = "HappyClaw-" + UUID().uuidString
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"archive\"; filename=\"\(name)\"\r\nContent-Type: application/zip\r\n\r\n".utf8)
        body.append(data); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let _: HCJSON = try await requestRawBody("POST", path: "/api/skills/import/archive", bodyData: body, extraHeaders: ["Content-Type": "multipart/form-data; boundary=\(boundary)"])
    }
}

public extension HappyClawAPIClient {
    func passkeyRegistrationOptions(password: String, code: String) async throws -> HCJSON {
        var body: [String: HCJSON] = ["password": .string(password)]
        if !code.isEmpty { body["code"] = .string(code) }
        return try await request("POST", path: "/api/auth/passkeys/options", body: HCJSON.object(body))
    }
    func registerPasskey(response: HCJSON, name: String) async throws {
        let _: HCJSON = try await request("POST", path: "/api/auth/passkeys", body: HCJSON.object(["response": response, "name": .string(name)]))
    }
}

public extension HappyClawAPIClient {
    func saveWorkspaceProviderEnvironment(jid: String, fields: [String: String]) async throws {
        let allowed: Set<String> = ["anthropicBaseUrl", "anthropicAuthToken", "anthropicApiKey", "claudeCodeOauthToken", "anthropicModel"]
        guard Set(fields.keys).isSubset(of: allowed) else { throw HappyClawAPIError.decodingError("环境变量字段无效") }
        let _: HCJSON = try await request("PUT", path: "/api/groups/\(encodePathSegment(jid))/env", body: HCJSON.strings(fields))
    }
    func uploadAccountAvatar(data: Data, mimeType: String) async throws -> UserPublic {
        guard data.count <= 3 * 1024 * 1024, ["image/jpeg", "image/png", "image/gif", "image/webp"].contains(mimeType) else { throw HappyClawAPIError.decodingError("头像需为不超过 3 MB 的 JPG、PNG、GIF 或 WebP 图片") }
        let boundary = "HappyClaw-" + UUID().uuidString
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"avatar\"; filename=\"avatar\"\r\nContent-Type: \(mimeType)\r\n\r\n".utf8)
        body.append(data); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        struct Result: Decodable { let user: UserPublic }
        let result: Result = try await requestRawBody("POST", path: "/api/auth/avatar", queryItems: [.init(name: "target", value: "user")], bodyData: body,
            extraHeaders: ["Content-Type": "multipart/form-data; boundary=\(boundary)"])
        return result.user
    }
}
