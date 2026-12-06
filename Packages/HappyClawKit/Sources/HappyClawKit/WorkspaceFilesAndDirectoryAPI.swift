import Foundation

public struct CreatedHostDirectory: Codable, Sendable, Equatable {
    public let path: String
    public let name: String

    public init(path: String, name: String) {
        self.path = path
        self.name = name
    }
}

/// Incremental workspace file & host directory endpoints complementing `ReviewAPI.swift` and `WorkflowAPI.swift`
/// without duplicating any route or model.
public extension HappyClawAPIClient {
    /// Lists files and subdirectories inside a workspace (or worktree session when `sessionId` is set).
    func fetchWorkspaceFiles(
        workspaceJid: String,
        sessionId: String?,
        subpath: String = ""
    ) async throws -> [WorkspaceFileEntry] {
        struct FilesEnvelope: Decodable {
            let files: [WorkspaceFileEntry]?
            let entries: [WorkspaceFileEntry]?
        }
        let encoded = encodePathSegment(workspaceJid)
        var items: [URLQueryItem] = []
        if let sessionId, !sessionId.isEmpty {
            items.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        if !subpath.isEmpty {
            items.append(URLQueryItem(name: "path", value: subpath))
        }
        let envelope: FilesEnvelope = try await request(
            "GET",
            path: "/api/groups/\(encoded)/files",
            queryItems: items
        )
        return envelope.files ?? envelope.entries ?? []
    }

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

    /// Creates a new folder on the host filesystem under `parentPath` (`POST /api/browse/directories`).
    func createHostDirectory(parentPath: String, name: String) async throws -> CreatedHostDirectory {
        struct Body: Encodable {
            let parentPath: String
            let name: String
        }
        struct Envelope: Decodable {
            let path: String?
            let name: String?
        }
        let res: Envelope = try await request(
            "POST",
            path: "/api/browse/directories",
            body: Body(parentPath: parentPath, name: name)
        )
        let fallbackPath = parentPath.hasSuffix("/") ? "\(parentPath)\(name)" : "\(parentPath)/\(name)"
        return CreatedHostDirectory(path: res.path ?? fallbackPath, name: res.name ?? name)
    }
}
