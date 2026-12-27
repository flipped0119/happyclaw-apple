import Foundation

/// Full-domain REST API extensions mirroring HappyClaw Web backend routes (`/api/*`).
/// Keep each domain grouped to maintain 1:1 parity when new Web routes ship.
public extension HappyClawAPIClient {
    // MARK: - Workspaces & Chat Extended

    func createWorkspace(
        name: String,
        folder: String? = nil,
        executionMode: String = "host",
        agentProfileId: String? = nil,
        customCwd: String? = nil,
        workMode: String? = nil,
        additionalMounts: [HostMount] = []
    ) async throws -> WorkspaceGroup {
        struct CreateWorkspaceBody: Encodable {
            let name: String
            let execution_mode: String
            let agent_profile_id: String?
            let custom_cwd: String?
            let work_mode: String?
            let additional_mounts: [HostMount]?
        }
        struct Envelope: Decodable {
            let success: Bool?
            let jid: String?
            let group: WorkspaceGroupPayload?
        }
        let cleanedCwd = customCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCwd = (executionMode == "host" && cleanedCwd?.isEmpty == false) ? cleanedCwd : nil
        let env: Envelope = try await request(
            "POST",
            path: "/api/groups",
            body: CreateWorkspaceBody(
                name: name,
                execution_mode: executionMode,
                agent_profile_id: agentProfileId,
                custom_cwd: effectiveCwd,
                work_mode: workMode,
                additional_mounts: additionalMounts.isEmpty ? nil : additionalMounts
            )
        )
        let jid = env.jid ?? "web:\(UUID().uuidString.lowercased())"
        if let raw = env.group {
            return raw.workspace(jid: jid, fallbackCwd: effectiveCwd)
        }
        return WorkspaceGroup(
            jid: jid,
            name: name,
            folder: folder ?? name,
            workMode: workMode ?? "single",
            executionMode: executionMode,
            customCwd: effectiveCwd
        )
    }


    func updateWorkspace(jid: String, name: String? = nil, workMode: String? = nil) async throws {
        struct Body: Encodable {
            let name: String?
            let work_mode: String?
        }
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(jid)
        let _: Ack = try await request(
            "PATCH",
            path: "/api/groups/\(encoded)",
            body: Body(name: name, work_mode: workMode)
        )
    }

    func renameWorkspace(jid: String, name: String) async throws {
        try await updateWorkspace(jid: jid, name: name, workMode: nil)
    }

    func deleteWorkspace(jid: String) async throws {
        let encoded = encodePathSegment(jid)
        let _: EmptyJSON = try await request("DELETE", path: "/api/groups/\(encoded)")
    }

    func renameSession(workspaceJid: String, sessionId: String, name: String) async throws {
        struct Body: Encodable { let name: String }
        let encodedWs = encodePathSegment(workspaceJid)
        let encodedSid = encodePathSegment(sessionId)
        let _: EmptyJSON = try await request(
            "PATCH",
            path: "/api/groups/\(encodedWs)/sessions/\(encodedSid)",
            body: Body(name: name)
        )
    }

    func deleteSession(workspaceJid: String, sessionId: String) async throws {
        let encodedWs = encodePathSegment(workspaceJid)
        let encodedSid = encodePathSegment(sessionId)
        let _: EmptyJSON = try await request(
            "DELETE",
            path: "/api/groups/\(encodedWs)/sessions/\(encodedSid)"
        )
    }

    func resetSession(workspaceJid: String, sessionId: String) async throws {
        struct Body: Encodable { let agentId: String }
        let encoded = encodePathSegment(workspaceJid)
        let _: EmptyJSON = try await request(
            "POST",
            path: "/api/groups/\(encoded)/reset-session",
            body: Body(agentId: sessionId)
        )
    }

    func fetchModelOptions(workspaceJid: String) async throws -> [ModelOptionItem] {
        let encoded = encodePathSegment(workspaceJid)
        let env: RawModelSelectionEnvelope = try await request("GET", path: "/api/groups/\(encoded)/model-options")
        return Self.buildModelConnections(env.options ?? []).flatMap(\.models)
    }

    func fetchModelSelection(workspaceJid: String, sessionId: String) async throws -> SessionModelSelectionState {
        let encoded = encodePathSegment(workspaceJid)
        let env: RawModelSelectionEnvelope = try await request(
            "GET",
            path: "/api/groups/\(encoded)/model-selection",
            queryItems: [URLQueryItem(name: "agentId", value: sessionId)]
        )
        return Self.decodeModelSelectionState(env)
    }

    /// Clears cached per-workspace `/hydrate` 403 entries (e.g. after workspace permissions refresh).
    func resetHydrationForbiddenWorkspaces() {
        hydrationForbiddenWorkspaces.removeAll()
    }

    private func isHydrationForbiddenForWorkspace(_ workspaceJid: String, now: Date = Date()) -> Bool {
        guard let recordedAt = hydrationForbiddenWorkspaces[workspaceJid] else {
            return false
        }
        if now.timeIntervalSince(recordedAt) < Self.hydrationForbiddenTTL {
            return true
        }
        hydrationForbiddenWorkspaces.removeValue(forKey: workspaceJid)
        return false
    }

    /// Returns `true` when declared server capabilities omit `hydrate`, after observing that a
    /// legacy server lacks `/hydrate`, or while `/hydrate` is in the 403 cooldown for `workspaceJid`.
    func isSessionHydrationUnsupported(workspaceJid: String? = nil) -> Bool {
        if let caps = cachedCapabilities, caps.isDeclared {
            if !caps.hydrate { return true }
        } else if supportsSessionHydration == false {
            return true
        }
        if let workspaceJid, isHydrationForbiddenForWorkspace(workspaceJid) {
            return true
        }
        return false
    }

    /// Distinguishes a missing `/hydrate` route (405/501 or structured missing-route code) from a
    /// resource-level 404. Servers declaring `/api/capabilities` bypass this heuristic completely.
    static func isHydrationEndpointUnavailable(status: Int, message: String, code: String?) -> Bool {
        if status == 405 || status == 501 { return true }
        guard status == 404 else { return false }
        if let known = HappyClawErrorCode.from(code) { return known.isMissingRouteCode }
        if let code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "404 not found"
            || normalized.contains("cannot get")
            || normalized.contains("route not found")
            || normalized.contains("endpoint not found")
            || normalized.contains("no route")
            || normalized.contains("not implemented")
    }

    /// Single-RTT session hydration endpoint (`GET /api/groups/:jid/sessions/:id/hydrate`)
    /// returning messages, model selection, queued follow-ups, and context usage together.
    func fetchSessionHydration(
        workspaceJid: String,
        sessionId: String,
        limit: Int = 50
    ) async throws -> SessionHydrationPayload {
        let capabilityDisablesHydrate = cachedCapabilities?.isDeclared == true && cachedCapabilities?.hydrate == false
        if capabilityDisablesHydrate || supportsSessionHydration == false {
            throw HappyClawAPIError.serverError(
                status: 404,
                message: "Session hydration endpoint unsupported",
                code: HappyClawErrorCode.hydrateUnsupported.rawValue
            )
        }
        if isHydrationForbiddenForWorkspace(workspaceJid) {
            throw HappyClawAPIError.serverError(
                status: 403,
                message: "Session hydration forbidden for workspace",
                code: HappyClawErrorCode.hydrateForbidden.rawValue
            )
        }
        struct RawHydrateEnvelope: Decodable {
            // Require `messages` to be explicitly present so legacy servers/stubs returning `{}`
            // fail decoding and cleanly fall back to the individual endpoints.
            let messages: ResilientArray<ChatMessage>
            let hasMore: Bool?
            let modelSelection: RawModelSelectionEnvelope?
            let followUps: ResilientArray<QueuedFollowUp>?
            let contextUsage: ContextUsage?
        }
        let encodedWs = encodePathSegment(workspaceJid)
        let encodedSid = encodePathSegment(sessionId)
        let env: RawHydrateEnvelope
        do {
            env = try await request(
                "GET",
                path: "/api/groups/\(encodedWs)/sessions/\(encodedSid)/hydrate",
                queryItems: [URLQueryItem(name: "limit", value: String(limit))]
            )
        } catch let HappyClawAPIError.serverError(status, message, code, retryAfter, extra) {
            if status == 403 {
                hydrationForbiddenWorkspaces[workspaceJid] = Date()
            } else if Self.isHydrationEndpointUnavailable(status: status, message: message, code: code) {
                supportsSessionHydration = false
            }
            throw HappyClawAPIError.serverError(
                status: status,
                message: message,
                code: code,
                retryAfter: retryAfter,
                extra: extra
            )
        }
        supportsSessionHydration = true
        hydrationForbiddenWorkspaces.removeValue(forKey: workspaceJid)
        env.messages.logDroppedIfNeeded(context: "GET /hydrate messages")
        env.followUps?.logDroppedIfNeeded(context: "GET /hydrate followUps")
        let ordered = MessagePageOrdering.chronological(env.messages.elements)
        return SessionHydrationPayload(
            messages: ordered,
            hasMore: env.hasMore ?? false,
            modelSelection: env.modelSelection.map { Self.decodeModelSelectionState($0) },
            followUps: env.followUps?.elements ?? [],
            contextUsage: env.contextUsage
        )
    }

    func updateModelSelection(
        workspaceJid: String,
        sessionId: String,
        modelConfigId: String?,
        model: String?,
        effort: String? = nil
    ) async throws -> SessionModelSelectionState {
        struct Body: Encodable {
            let agentId: String
            let modelConfigId: String?
            let model: String?
            let effort: String?

            enum CodingKeys: String, CodingKey {
                case agentId, modelConfigId, model, effort
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(agentId, forKey: .agentId)
                // Always encode explicit null when resetting to default so Zod nullable() accepts it.
                if let modelConfigId {
                    try container.encode(modelConfigId, forKey: .modelConfigId)
                } else {
                    try container.encodeNil(forKey: .modelConfigId)
                }
                if let model {
                    try container.encode(model, forKey: .model)
                } else {
                    try container.encodeNil(forKey: .model)
                }
                if let effort {
                    try container.encode(effort, forKey: .effort)
                } else {
                    try container.encodeNil(forKey: .effort)
                }
            }
        }
        let encoded = encodePathSegment(workspaceJid)
        let env: RawModelSelectionEnvelope = try await request(
            "PUT",
            path: "/api/groups/\(encoded)/model-selection",
            body: Body(agentId: sessionId, modelConfigId: modelConfigId, model: model, effort: effort)
        )
        return Self.decodeModelSelectionState(env)
    }

    func clearHistory(workspaceJid: String, sessionId: String) async throws {
        try await resetSession(workspaceJid: workspaceJid, sessionId: sessionId)
    }

    // MARK: - Agent Profiles (/api/agent-profiles)

    func fetchAgentProfiles() async throws -> [AgentProfile] {
        struct Envelope: Decodable {
            let profiles: ResilientArray<AgentProfile>?
            let items: ResilientArray<AgentProfile>?
        }
        let env: Envelope = try await request("GET", path: "/api/agent-profiles")
        let resilient = env.profiles ?? env.items ?? ResilientArray()
        resilient.logDroppedIfNeeded(context: "GET /api/agent-profiles")
        return resilient.elements
    }

    // MARK: - Automations & Work Items (/api/automations, /api/work-items)

    func fetchAutomations() async throws -> [AutomationItem] {
        struct Envelope: Decodable {
            let automations: ResilientArray<AutomationItem>?
            let items: ResilientArray<AutomationItem>?
        }
        let env: Envelope = try await request("GET", path: "/api/automations")
        let resilient = env.automations ?? env.items ?? ResilientArray()
        resilient.logDroppedIfNeeded(context: "GET /api/automations")
        return resilient.elements
    }

    func pauseAutomation(id: String) async throws {
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(id)
        let _: Ack = try await request("POST", path: "/api/automations/\(encoded)/pause")
    }

    func resumeAutomation(id: String) async throws {
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(id)
        let _: Ack = try await request("POST", path: "/api/automations/\(encoded)/resume")
    }

    func runAutomationNow(id: String) async throws {
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(id)
        let _: Ack = try await request("POST", path: "/api/automations/\(encoded)/run")
    }

    func fetchAutomationRuns(id: String) async throws -> [AutomationRunRecord] {
        struct Envelope: Decodable { let runs: ResilientArray<AutomationRunRecord>? }
        let encoded = encodePathSegment(id)
        let env: Envelope = try await request("GET", path: "/api/automations/\(encoded)/runs")
        env.runs?.logDroppedIfNeeded(context: "GET /api/automations/\(id)/runs")
        return env.runs?.elements ?? []
    }

    func fetchWorkItems() async throws -> [WorkItem] {
        struct Envelope: Decodable { let items: ResilientArray<WorkItem> }
        let env: Envelope = try await request("GET", path: "/api/work-items", queryItems: [URLQueryItem(name: "needs", value: "me")])
        env.items.logDroppedIfNeeded(context: "GET /api/work-items")
        return env.items.elements
    }

    // MARK: - Workspace Memory (/api/memory)

    func fetchMemoryItems(workspaceJid: String, query: String? = nil) async throws -> [WorkspaceMemoryItem] {
        struct SearchHit: Decodable { let item: WorkspaceMemoryItem }
        struct Envelope: Decodable {
            let items: ResilientArray<WorkspaceMemoryItem>?
            let hits: ResilientArray<SearchHit>?
        }
        let encoded = encodePathSegment(workspaceJid)
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let env: Envelope = try await request(
                "GET",
                path: "/api/memory/workspaces/\(encoded)/items/search",
                queryItems: [URLQueryItem(name: "q", value: query)]
            )
            if let hits = env.hits {
                hits.logDroppedIfNeeded(context: "GET /api/memory/search hits")
                return hits.elements.map(\.item)
            }
            env.items?.logDroppedIfNeeded(context: "GET /api/memory/search items")
            return env.items?.elements ?? []
        }
        let env: Envelope = try await request("GET", path: "/api/memory/workspaces/\(encoded)/items")
        env.items?.logDroppedIfNeeded(context: "GET /api/memory/items")
        return env.items?.elements ?? []
    }

    // MARK: - Capabilities (Skills, MCP, Plugins, Channels)

    func fetchSkills() async throws -> [SkillItem] {
        struct RawSkill: Decodable {
            let id: String
            let name: String?
            let description: String?
            let source: String?
            let enabled: Bool?
        }
        struct Envelope: Decodable {
            let skills: ResilientArray<RawSkill>?
            let items: ResilientArray<RawSkill>?
        }
        let env: Envelope = try await request("GET", path: "/api/skills")
        let resilient = env.skills ?? env.items ?? ResilientArray()
        resilient.logDroppedIfNeeded(context: "GET /api/skills")
        return resilient.elements.map {
            SkillItem(id: $0.id, name: $0.name ?? $0.id, description: $0.description, source: $0.source, enabled: $0.enabled ?? true)
        }
    }

    func fetchMcpServers() async throws -> [McpServerItem] {
        struct RawMcp: Decodable {
            let id: String
            let name: String?
            let transport: String?
            let type: String?
            let status: String?
            let enabled: Bool?
            let runtimeAvailable: Bool?
            let toolCount: Int?
            let sourceKey: String?
            let source: String?
        }
        struct Envelope: Decodable {
            let servers: ResilientArray<RawMcp>?
            let items: ResilientArray<RawMcp>?
        }
        let env: Envelope = try await request("GET", path: "/api/mcp-servers")
        let resilient = env.servers ?? env.items ?? ResilientArray()
        resilient.logDroppedIfNeeded(context: "GET /api/mcp-servers")
        return resilient.elements.map { raw in
            let isEnabled = raw.enabled ?? true
            let resolvedStatus: String? = raw.status ?? (!isEnabled ? "disabled" : (raw.runtimeAvailable == false ? "unavailable" : "connected"))
            let resolvedSourceKey = raw.sourceKey ?? raw.source.map { "\($0):\(raw.id)" }
            return McpServerItem(
                id: raw.id,
                name: raw.name ?? raw.id,
                transport: raw.transport ?? raw.type,
                status: resolvedStatus,
                enabled: isEnabled,
                toolCount: raw.toolCount,
                sourceKey: resolvedSourceKey
            )
        }
    }

    func fetchPlugins() async throws -> [PluginItem] {
        struct RawPlugin: Decodable {
            let id: String?
            let fullId: String?
            let name: String?
            let marketplace: String?
            let description: String?
            let enabled: Bool?
        }
        struct Envelope: Decodable { let plugins: ResilientArray<RawPlugin>? }
        let env: Envelope = try await request("GET", path: "/api/plugins")
        env.plugins?.logDroppedIfNeeded(context: "GET /api/plugins")
        return (env.plugins?.elements ?? []).compactMap { item in
            guard let id = item.fullId ?? item.id else { return nil }
            return PluginItem(id: id, name: item.name ?? id, marketplace: item.marketplace, description: item.description, enabled: item.enabled ?? true)
        }
    }

    func fetchChannelAccounts() async throws -> [ChannelAccountItem] {
        struct Envelope: Decodable {
            let accounts: ResilientArray<RawChannelAccountPayload>?
            let items: ResilientArray<RawChannelAccountPayload>?
        }
        let env: Envelope = try await request("GET", path: "/api/channel-accounts")
        let resilient = env.accounts ?? env.items ?? ResilientArray()
        resilient.logDroppedIfNeeded(context: "GET /api/channel-accounts")
        return resilient.elements.map { $0.toModel() }
    }

    // MARK: - Observability (Usage, Billing, Monitor)

    func fetchUsageSummary() async throws -> UsageSummary {
        struct RawBreakdownRow: Decodable {
            let model: String?
            let source: String?
            let input_tokens: Int?
            let output_tokens: Int?
            let cost_usd: Double?
            let provider_estimated_cost_usd: Double?
            let inputTokens: Int?
            let outputTokens: Int?
            let costUSD: Double?
            let providerEstimatedCostUSD: Double?
        }
        struct RawUsage: Decodable {
            let totalTokens: Int?
            let totalRequests: Int?
            let cacheHitRate: Double?
            let estimatedCostUSD: Double?
            let byModel: [UsageModelStat]?
            let bySource: [UsageSourceStat]?
            let summary: UsageStatsTotals?
            let breakdown: [RawBreakdownRow]?

            enum CodingKeys: String, CodingKey {
                case totalTokens, totalRequests, cacheHitRate, estimatedCostUSD, byModel, bySource, summary, breakdown
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                totalTokens = try c.decodeIfPresent(Int.self, forKey: .totalTokens)
                totalRequests = try c.decodeIfPresent(Int.self, forKey: .totalRequests)
                cacheHitRate = try c.decodeIfPresent(Double.self, forKey: .cacheHitRate)
                estimatedCostUSD = try c.decodeIfPresent(Double.self, forKey: .estimatedCostUSD)
                byModel = try c.decodeIfPresent([UsageModelStat].self, forKey: .byModel)
                bySource = try? c.decode([UsageSourceStat].self, forKey: .bySource)
                summary = try c.decodeIfPresent(UsageStatsTotals.self, forKey: .summary)
                breakdown = try c.decodeIfPresent([RawBreakdownRow].self, forKey: .breakdown)
            }
        }
        let raw: RawUsage = try await request("GET", path: "/api/usage/stats")
        func aggregate<Stat>(
            by key: KeyPath<RawBreakdownRow, String?>,
            make: (String, Int, Int, Double?) -> Stat
        ) -> [Stat] {
            var totals: [String: (input: Int, output: Int, cost: Double)] = [:]
            for row in raw.breakdown ?? [] {
                guard let name = row[keyPath: key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { continue }
                var stat = totals[name] ?? (0, 0, 0)
                stat.input += row.input_tokens ?? row.inputTokens ?? 0
                stat.output += row.output_tokens ?? row.outputTokens ?? 0
                let estimate = row.provider_estimated_cost_usd ?? row.providerEstimatedCostUSD
                stat.cost += row.cost_usd ?? row.costUSD ?? estimate ?? 0
                totals[name] = stat
            }
            return totals.sorted { lhs, rhs in
                let left = lhs.value.input + lhs.value.output
                let right = rhs.value.input + rhs.value.output
                return left == right ? lhs.key < rhs.key : left > right
            }.map { name, stat in
                make(name, stat.input, stat.output, stat.cost > 0 ? stat.cost : nil)
            }
        }
        let sources = aggregate(by: \.source, make: UsageSourceStat.init)
        let bySource = sources.isEmpty ? (raw.bySource ?? []) : sources
        if let totals = raw.summary {
            let models = aggregate(by: \.model, make: UsageModelStat.init)
            return totals.summary(
                fallbackHitRate: raw.cacheHitRate,
                byModel: models.isEmpty ? (raw.byModel ?? []) : models,
                bySource: bySource
            )
        }
        return UsageSummary(
            totalTokens: raw.totalTokens ?? 0,
            totalRequests: raw.totalRequests ?? 0,
            cacheHitRate: raw.cacheHitRate,
            estimatedCostUSD: raw.estimatedCostUSD,
            byModel: raw.byModel ?? [],
            bySource: bySource
        )
    }

    func fetchMonitorStatus() async throws -> MonitorSystemStatus {
        struct RawGroupLane: Decodable {
            let active: Bool?
        }
        struct RawVersions: Decodable {
            let host: String?
            let container: String?
            let latest: String?
        }
        struct RawStatus: Decodable {
            let ok: Bool?
            let healthy: Bool?
            let version: String?
            let activeSessions: Int?
            let activeTotal: Int?
            let activeHostProcesses: Int?
            let activeContainers: Int?
            let queueLength: Int?
            let uptime: Int?
            let uptimeDisplay: String?
            let groups: [RawGroupLane]?
            let claudeCodeVersions: RawVersions?
        }
        let raw: RawStatus = try await request("GET", path: "/api/status")
        let inferredActiveSessions = raw.activeSessions
            ?? raw.activeTotal
            ?? (raw.groups?.filter { $0.active == true }.count ?? 0)
        let formattedUptime: String
        if let display = raw.uptimeDisplay, !display.isEmpty {
            formattedUptime = display
        } else if let seconds = raw.uptime, seconds >= 0 {
            let days = seconds / 86_400
            let hours = (seconds % 86_400) / 3_600
            let mins = (seconds % 3_600) / 60
            if days > 0 {
                formattedUptime = "\(days)天 \(hours)小时 \(mins)分"
            } else if hours > 0 {
                formattedUptime = "\(hours)小时 \(mins)分"
            } else {
                formattedUptime = "\(mins)分钟"
            }
        } else if let q = raw.queueLength {
            formattedUptime = "队列等待 \(q)"
        } else {
            formattedUptime = "运行正常"
        }
        let resolvedVersion = raw.version
            ?? raw.claudeCodeVersions?.host
            ?? raw.claudeCodeVersions?.latest
            ?? "HappyClaw"
        return MonitorSystemStatus(
            healthy: raw.healthy ?? raw.ok ?? true,
            version: resolvedVersion,
            activeSessions: inferredActiveSessions,
            activeContainers: raw.activeContainers ?? 0,
            uptimeDisplay: formattedUptime
        )
    }

    // MARK: - Model Options Decoding Helpers (1:1 parity with HappyClaw Web ModelSelector)

    private static func decodeModelSelectionState(_ env: RawModelSelectionEnvelope) -> SessionModelSelectionState {
        let connections = buildModelConnections(
            env.options ?? [],
            pinnedConfigId: env.selectedModelConfigId,
            pinnedModel: env.selectedModel
        )
        let flattened = connections.flatMap(\.models)
        let defaultSource = ModelDefaultSource(rawValue: env.default?.source ?? "") ?? .none
        return SessionModelSelectionState(
            selectedModelConfigId: env.selectedModelConfigId,
            selectedModel: env.selectedModel,
            selectedEffort: env.selectedEffort,
            defaultSource: defaultSource,
            defaultModelConfigId: env.default?.modelConfigId,
            defaultModel: env.default?.model,
            defaultEffort: env.default?.effort,
            defaultConnectionMissing: env.default?.connectionMissing ?? false,
            connections: connections,
            options: flattened
        )
    }

    private static let fallbackStandardEfforts = ["low", "medium", "high", "max"]

    private static func buildModelConnections(
        _ rawOptions: [RawModelProviderOption],
        pinnedConfigId: String? = nil,
        pinnedModel: String? = nil
    ) -> [ModelConnectionOption] {
        var connections: [ModelConnectionOption] = []
        for provider in rawOptions {
            let configId = provider.id ?? UUID().uuidString.lowercased()
            let providerName = provider.name ?? provider.id ?? "默认连接"
            let kind = ModelConnectionKind(rawValue: provider.kind ?? "") ?? .official
            let needsReauth = provider.codex?.needsReauth ?? false
            let usable = (provider.usable ?? true) && !needsReauth
            let trimmedOwnModel = provider.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let pinnedForConnection: String? = (pinnedConfigId == configId)
                ? pinnedModel?.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            var items: [ModelOptionItem] = []

            if kind == .codex, let codex = provider.codex {
                let codexModels = codex.models ?? []
                if let pinned = pinnedForConnection,
                   !pinned.isEmpty,
                   !codexModels.contains(where: { $0.value == pinned }) {
                    items.append(ModelOptionItem(
                        model: pinned,
                        displayName: pinned,
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: .codex,
                        efforts: [],
                        defaultEffort: codex.defaultEffort,
                        effortsSource: codex.source,
                        usable: usable,
                        needsReauth: needsReauth
                    ))
                }
                if !codexModels.isEmpty {
                    for entry in codexModels {
                        items.append(ModelOptionItem(
                            model: entry.value,
                            displayName: entry.label ?? entry.value,
                            provider: providerName,
                            modelConfigId: configId,
                            connectionKind: .codex,
                            contextWindow: nil,
                            efforts: entry.efforts ?? [],
                            defaultEffort: entry.defaultEffort ?? codex.defaultEffort,
                            effortsSource: codex.source,
                            usable: usable,
                            needsReauth: needsReauth
                        ))
                    }
                } else if let fallback = codex.defaultModel ?? provider.model, !fallback.isEmpty {
                    items.append(ModelOptionItem(
                        model: fallback,
                        displayName: fallback,
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: .codex,
                        efforts: [],
                        defaultEffort: codex.defaultEffort,
                        effortsSource: codex.source,
                        usable: usable,
                        needsReauth: needsReauth
                    ))
                }
            } else if let models = provider.models, !models.isEmpty {
                // Mirror Web ModelSelector.tsx optionRows():
                // 1) Preserve pinned model if missing from connection list.
                if let pinned = pinnedForConnection,
                   !pinned.isEmpty,
                   pinned != trimmedOwnModel,
                   !models.contains(where: { $0.id == pinned }) {
                    items.append(ModelOptionItem(
                        model: pinned,
                        displayName: pinned,
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: kind,
                        contextWindow: nil,
                        efforts: [],
                        defaultEffort: nil,
                        effortsSource: nil,
                        usable: usable,
                        needsReauth: false
                    ))
                }
                // 2) A relay without a model of its own still exposes the pass-through row.
                if trimmedOwnModel.isEmpty {
                    items.append(ModelOptionItem(
                        model: "",
                        displayName: "由中转站决定",
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: kind,
                        contextWindow: nil,
                        efforts: [],
                        defaultEffort: nil,
                        effortsSource: nil,
                        usable: usable,
                        needsReauth: false
                    ))
                } else if !models.contains(where: { $0.id == trimmedOwnModel }) {
                    // 3) Ensure the connection's own default model is never hidden if absent from models[].
                    items.append(ModelOptionItem(
                        model: trimmedOwnModel,
                        displayName: trimmedOwnModel,
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: kind,
                        contextWindow: nil,
                        efforts: [],
                        defaultEffort: nil,
                        effortsSource: nil,
                        usable: usable,
                        needsReauth: false
                    ))
                }
                for entry in models {
                    let resolvedEfforts: [String]
                    if let explicit = entry.efforts, !explicit.isEmpty {
                        resolvedEfforts = explicit
                    } else if entry.effortsSource == "none" {
                        resolvedEfforts = fallbackStandardEfforts
                    } else {
                        resolvedEfforts = []
                    }
                    items.append(ModelOptionItem(
                        model: entry.id,
                        displayName: entry.displayName ?? entry.label ?? entry.name ?? entry.id,
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: kind,
                        contextWindow: entry.contextWindow,
                        efforts: resolvedEfforts,
                        defaultEffort: entry.defaultEffort,
                        effortsSource: entry.effortsSource,
                        usable: usable,
                        needsReauth: false
                    ))
                }
            } else {
                // Mirror Web ModelSelector: third_party relays without explicit model list expose
                // a pass-through row (`model = ""` -> "由中转站决定") or their configured default model.
                items.append(ModelOptionItem(
                    model: trimmedOwnModel,
                    displayName: trimmedOwnModel.isEmpty ? "由中转站决定" : trimmedOwnModel,
                    provider: providerName,
                    modelConfigId: configId,
                    connectionKind: kind,
                    contextWindow: nil,
                    efforts: [],
                    defaultEffort: nil,
                    effortsSource: nil,
                    usable: usable,
                    needsReauth: false
                ))
            }

            connections.append(ModelConnectionOption(
                id: configId,
                name: providerName,
                kind: kind,
                defaultModel: provider.codex?.defaultModel ?? provider.model,
                usable: usable,
                needsReauth: needsReauth,
                models: items
            ))
        }
        return connections
    }
}

private struct RawModelSelectionDefault: Decodable {
    let source: String?
    let modelConfigId: String?
    let model: String?
    let effort: String?
    let connectionMissing: Bool?
}

private struct RawConnectionModelChoice: Decodable {
    let id: String
    let displayName: String?
    let label: String?
    let name: String?
    let contextWindow: Int?
    let efforts: [String]?
    let defaultEffort: String?
    let effortsSource: String?
}

private struct RawCodexModelChoice: Decodable {
    let value: String
    let label: String?
    let efforts: [String]?
    let defaultEffort: String?
}

private struct RawCodexSelectionView: Decodable {
    let defaultModel: String?
    let defaultEffort: String?
    let source: String?
    let needsReauth: Bool?
    let models: [RawCodexModelChoice]?
}

private struct RawModelProviderOption: Decodable {
    let id: String?
    let name: String?
    let kind: String?
    let model: String?
    let usable: Bool?
    let models: [RawConnectionModelChoice]?
    let codex: RawCodexSelectionView?
}

public struct SessionHydrationPayload: Sendable {
    public let messages: [ChatMessage]
    public let hasMore: Bool
    public let modelSelection: SessionModelSelectionState?
    public let followUps: [QueuedFollowUp]
    public let contextUsage: ContextUsage?

    public init(
        messages: [ChatMessage],
        hasMore: Bool,
        modelSelection: SessionModelSelectionState?,
        followUps: [QueuedFollowUp],
        contextUsage: ContextUsage?
    ) {
        self.messages = messages
        self.hasMore = hasMore
        self.modelSelection = modelSelection
        self.followUps = followUps
        self.contextUsage = contextUsage
    }
}

private struct RawModelSelectionEnvelope: Decodable {
    let selectedModelConfigId: String?
    let selectedModel: String?
    let selectedEffort: String?
    let `default`: RawModelSelectionDefault?
    let options: [RawModelProviderOption]?
}
