import Foundation

public extension HappyClawAPIClient {
    /// Fetches the read-only Auto Dream consolidation status for a workspace
    /// (`GET /api/memory/workspaces/:workspaceJid/dream`).
    ///
    /// Gracefully returns `nil` for 403/404/405/501/503 responses (legacy server without Auto Dream,
    /// guest or non-owner access, or standby rollout slot) so callers never block the memory list.
    func fetchWorkspaceMemoryDreamStatus(
        workspaceJid: String,
        forceFresh: Bool = false
    ) async throws -> WorkspaceMemoryDreamStatus? {
        let encoded = encodePathSegment(workspaceJid)
        do {
            return try await request(
                "GET",
                path: "/api/memory/workspaces/\(encoded)/dream",
                extraHeaders: forceFresh ? ["Cache-Control": "no-cache"] : [:]
            )
        } catch let apiError as HappyClawAPIError {
            if let status = apiError.statusCode, [403, 404, 405, 501, 503].contains(status) {
                return nil
            }
            if apiError.knownCode?.isMissingRouteCode == true {
                return nil
            }
            throw apiError
        }
    }
}

private struct DreamConfigPatch: Decodable {
    let enabled: Bool?
    let mode: MemoryDreamMode?
    let minHours: Int?
    let minSessions: Int?
    let hasModelConfigId: Bool
    let modelConfigId: String?
    let hasModel: Bool
    let model: String?

    enum CodingKeys: String, CodingKey {
        case enabled, mode, minHours, minSessions, modelConfigId, model
        case modelConfigIdSnake = "model_config_id"
        case minHoursSnake = "min_hours"
        case minSessionsSnake = "min_sessions"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try? c.decodeIfPresent(Bool.self, forKey: .enabled)
        mode = try? c.decodeIfPresent(MemoryDreamMode.self, forKey: .mode)
        minHours = (try? c.decodeIfPresent(Int.self, forKey: .minHours))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .minHoursSnake))
        minSessions = (try? c.decodeIfPresent(Int.self, forKey: .minSessions))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .minSessionsSnake))
        hasModelConfigId = c.contains(.modelConfigId) || c.contains(.modelConfigIdSnake)
        modelConfigId = (try? c.decodeIfPresent(String.self, forKey: .modelConfigId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .modelConfigIdSnake))
        hasModel = c.contains(.model)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
    }

    func merged(into existing: MemoryDreamConfig) -> MemoryDreamConfig {
        MemoryDreamConfig(
            enabled: enabled ?? existing.enabled,
            mode: mode ?? existing.mode,
            minHours: minHours ?? existing.minHours,
            minSessions: minSessions ?? existing.minSessions,
            modelConfigId: hasModelConfigId ? modelConfigId : existing.modelConfigId,
            model: hasModel ? model : existing.model
        )
    }
}

private struct DreamConfigPatchResponse: Decodable {
    let success: Bool?
    let patch: DreamConfigPatch
    enum CodingKeys: CodingKey { case success, config }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = try? c.decodeIfPresent(Bool.self, forKey: .success)
        patch = try c.decodeIfPresent(DreamConfigPatch.self, forKey: .config) ?? DreamConfigPatch(from: decoder)
    }
}

public extension HappyClawAPIClient {
    /// Fresh-read variant of `fetchMemoryItems` bypassing response coalescing/cache after mutations.
    func fetchMemoryItemsFresh(workspaceJid: String, query: String? = nil) async throws -> [WorkspaceMemoryItem] {
        struct SearchHit: Decodable { let item: WorkspaceMemoryItem }
        struct Envelope: Decodable {
            let items: ResilientArray<WorkspaceMemoryItem>?
            let hits: ResilientArray<SearchHit>?
        }
        let encoded = encodePathSegment(workspaceJid)
        let headers = ["Cache-Control": "no-cache"]
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let env: Envelope = try await request(
                "GET",
                path: "/api/memory/workspaces/\(encoded)/items/search",
                queryItems: [URLQueryItem(name: "q", value: query)],
                extraHeaders: headers
            )
            if let hits = env.hits {
                hits.logDroppedIfNeeded(context: "GET /api/memory/search hits")
                return hits.elements.map(\.item)
            }
            env.items?.logDroppedIfNeeded(context: "GET /api/memory/search items")
            return env.items?.elements ?? []
        }
        let env: Envelope = try await request(
            "GET",
            path: "/api/memory/workspaces/\(encoded)/items",
            extraHeaders: headers
        )
        env.items?.logDroppedIfNeeded(context: "GET /api/memory/items")
        return env.items?.elements ?? []
    }

    func updateMemoryDreamConfig(
        workspaceJid: String,
        enabled: Bool? = nil,
        mode: MemoryDreamMode? = nil,
        merging existing: MemoryDreamConfig = MemoryDreamConfig()
    ) async throws -> MemoryDreamConfig {
        struct Patch: Encodable {
            let enabled: Bool?
            let mode: MemoryDreamMode?
        }
        let response: DreamConfigPatchResponse = try await request(
            "PATCH", path: "/api/memory/workspaces/\(encodePathSegment(workspaceJid))/dream/config",
            body: Patch(enabled: enabled, mode: mode)
        )
        guard response.success != false else {
            throw HappyClawAPIError.serverError(status: 200, message: "服务器拒绝了自动整理配置更新", code: nil)
        }
        let acknowledgedEnabled = enabled == nil || response.patch.enabled == enabled
        let acknowledgedMode = mode == nil || (response.patch.mode == mode && response.patch.mode != .unknown)
        let hasAnyField = response.patch.enabled != nil || response.patch.mode != nil
            || response.patch.minHours != nil || response.patch.minSessions != nil
            || response.patch.hasModelConfigId || response.patch.hasModel
        guard acknowledgedEnabled && acknowledgedMode && hasAnyField else {
            throw HappyClawAPIError.decodingError("服务器未确认自动整理配置变更")
        }
        return response.patch.merged(into: existing)
    }

    func runMemoryDream(workspaceJid: String, dryRun: Bool = false, force: Bool = true,
                        allowHighChurn: Bool = false) async throws -> MemoryDreamRunResult {
        struct Options: Encodable {
            let dryRun: Bool
            let force: Bool
            let allowHighChurn: Bool
        }
        return try await request("POST", path: "/api/memory/workspaces/\(encodePathSegment(workspaceJid))/dream/run",
                                 body: Options(dryRun: dryRun, force: force, allowHighChurn: allowHighChurn))
    }

    func undoMemoryDreamRun(workspaceJid: String, runId: String) async throws -> MemoryDreamUndoResult {
        try await request("POST", path: "/api/memory/workspaces/\(encodePathSegment(workspaceJid))/dream/runs/\(encodePathSegment(runId))/undo")
    }
}
