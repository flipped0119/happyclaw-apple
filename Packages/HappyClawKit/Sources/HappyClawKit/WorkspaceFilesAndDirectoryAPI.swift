import Foundation


/// Incremental host directory endpoints complementing `HappyClawAPIClient.fetchFiles`,
/// `ReviewAPI.swift`, and `WorkflowAPI.swift` without duplicating any route or model.
public extension HappyClawAPIClient {
    /// Opens the workspace working directory (or subpath) in the host machine's file manager (`POST /api/groups/:jid/files/open-directory`).
    func openWorkspaceDirectoryOnHost(
        workspaceJid: String,
        sessionId: String?,
        subpath: String = ""
    ) async throws {
        struct OpenBody: Encodable { let path: String }
        struct Ack: Decodable { let success: Bool? }
        let encodedJid = encodePathSegment(workspaceJid)
        var items: [URLQueryItem] = []
        if let sessionId, !sessionId.isEmpty {
            items.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        let _: Ack = try await request(
            "POST",
            path: "/api/groups/\(encodedJid)/files/open-directory",
            queryItems: items,
            body: OpenBody(path: subpath)
        )
    }

}
