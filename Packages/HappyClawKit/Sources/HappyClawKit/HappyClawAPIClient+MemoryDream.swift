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
