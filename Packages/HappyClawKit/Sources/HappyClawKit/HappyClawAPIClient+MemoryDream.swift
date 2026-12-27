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

private struct DreamConfigResponse: Decodable {
    let config: MemoryDreamConfig
    enum CodingKeys: CodingKey { case config }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        config = try c.decodeIfPresent(MemoryDreamConfig.self, forKey: .config) ?? MemoryDreamConfig(from: decoder)
    }
}

public extension HappyClawAPIClient {
    func updateMemoryDreamConfig(workspaceJid: String, enabled: Bool? = nil, mode: MemoryDreamMode? = nil) async throws -> MemoryDreamConfig {
        struct Patch: Encodable {
            let enabled: Bool?
            let mode: MemoryDreamMode?
        }
        let response: DreamConfigResponse = try await request(
            "PATCH", path: "/api/memory/workspaces/\(encodePathSegment(workspaceJid))/dream/config",
            body: Patch(enabled: enabled, mode: mode)
        )
        return response.config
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
