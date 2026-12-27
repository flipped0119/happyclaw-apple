import Foundation

/// Outcome of querying a session's SDK background tasks, distinguishing a real empty list from
/// an older server that does not expose the `/background-tasks` route yet.
public struct BackgroundTasksListOutcome: Sendable, Equatable {
    public let tasks: [SessionBackgroundTask]
    /// `true` when the server returned a route-missing response (e.g. 404/405/501 on an older
    /// server, or a non-API catch-all 200 without a `tasks` field). `false` for a normal response
    /// or a resource-level 404 ("Group not found" / "Session not found").
    public let endpointUnsupported: Bool

    public init(tasks: [SessionBackgroundTask], endpointUnsupported: Bool = false) {
        self.tasks = tasks
        self.endpointUnsupported = endpointUnsupported
    }
}

public extension HappyClawAPIClient {
    /// Lists live and recent SDK background tasks for a session
    /// (`GET /api/groups/:jid/agents/:agentId/background-tasks`).
    /// Gracefully returns `[]` on 404/405/501 so older servers without this route never surface errors.
    func listBackgroundTasks(
        workspaceJid: String,
        sessionId: String
    ) async throws -> [SessionBackgroundTask] {
        try await fetchBackgroundTasksOutcome(workspaceJid: workspaceJid, sessionId: sessionId).tasks
    }

    /// Detailed variant of `listBackgroundTasks(workspaceJid:sessionId:)` that distinguishes
    /// missing-route 404s (older server) from resource-level 404s (deleted session/group) so
    /// account stores can suppress repeat probes against unsupported servers.
    func fetchBackgroundTasksOutcome(
        workspaceJid: String,
        sessionId: String
    ) async throws -> BackgroundTasksListOutcome {
        struct Envelope: Decodable {
            let tasks: ResilientArray<SessionBackgroundTask>?
        }
        let path = "/api/groups/\(encodePathSegment(workspaceJid))/agents/\(encodePathSegment(sessionId))/background-tasks"
        do {
            // Pass `Cache-Control: no-cache` to bypass `HappyClawAPIClient.inFlightGets`'s
            // unstructured Task wrapper so Task cancellation (e.g. `AccountSession.close()`)
            // propagates immediately to the transport; `BackgroundTasksStore` owns coalescing.
            let env: Envelope = try await request(
                "GET",
                path: path,
                extraHeaders: ["Cache-Control": "no-cache"]
            )
            guard let resilient = env.tasks else {
                // A 200 JSON payload without `tasks` indicates the endpoint is unavailable.
                return BackgroundTasksListOutcome(tasks: [], endpointUnsupported: true)
            }
            resilient.logDroppedIfNeeded(context: "GET \(path)")
            return BackgroundTasksListOutcome(tasks: resilient.elements, endpointUnsupported: false)
        } catch let error as HappyClawAPIError where Self.isRouteMissing(error) {
            let unsupported = !Self.isBackgroundTaskResourceNotFound(error)
            return BackgroundTasksListOutcome(tasks: [], endpointUnsupported: unsupported)
        }
    }

    /// Reads the bounded UTF-8 tail output (last 64 KB) of an SDK background task
    /// (`GET /api/groups/:jid/agents/:agentId/background-tasks/:taskId/output`).
    /// Returns `nil` when the server answers 404/405/501 (older server, non-host workspace,
    /// non-admin user, or task without an output file).
    func fetchBackgroundTaskOutput(
        workspaceJid: String,
        sessionId: String,
        taskId: String
    ) async throws -> BackgroundTaskOutputTail? {
        let path = "/api/groups/\(encodePathSegment(workspaceJid))/agents/\(encodePathSegment(sessionId))/background-tasks/\(encodePathSegment(taskId))/output"
        do {
            // Bypass `inFlightGets` so view dismissal / manual refresh cancels or issues a fresh read immediately.
            return try await request(
                "GET",
                path: path,
                extraHeaders: ["Cache-Control": "no-cache"]
            )
        } catch let error as HappyClawAPIError where Self.isRouteMissing(error) {
            return nil
        }
    }

    /// Distinguishes resource-level 404 responses emitted by the `/background-tasks` handler
    /// (`"Group not found"` / `"Session not found"`) from a server-wide missing route 404.
    static func isBackgroundTaskResourceNotFound(_ error: HappyClawAPIError) -> Bool {
        if let known = error.knownCode {
            if known == .groupNotFound || known == .sessionNotFound { return true }
            if known.isMissingRouteCode { return false }
        }
        guard case let .serverError(status, message, _, _, _) = error, status == 404 else {
            return false
        }
        let lowered = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered == "group not found"
            || lowered == "session not found"
            || lowered == "agent not found"
    }
}
