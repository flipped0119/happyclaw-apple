import Foundation

// MARK: - RFC 4648 Base64URL Encoding (Matches HappyClaw Node `Buffer.from(p, 'utf-8').toString('base64url')`)

public enum HCBase64URL {
    public static func encode(_ string: String) -> String {
        Data(string.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Workspace File Content & Host Directory Models

public struct WorkspaceFileContent: Codable, Sendable, Equatable {
    public let content: String
    public let size: Int

    public init(content: String, size: Int) {
        self.content = content
        self.size = size
    }
}

public struct HCHostDirectoryEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let hasChildren: Bool

    public init(name: String, path: String, hasChildren: Bool = false) {
        self.name = name
        self.path = path
        self.hasChildren = hasChildren
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.path = try c.decode(String.self, forKey: .path)
        self.hasChildren = try c.decodeIfPresent(Bool.self, forKey: .hasChildren) ?? false
    }
}

public struct HCHostDirectoryListing: Codable, Sendable, Equatable {
    public let currentPath: String?
    public let parentPath: String?
    public let directories: [HCHostDirectoryEntry]
    public let hasAllowlist: Bool

    public init(
        currentPath: String? = nil,
        parentPath: String? = nil,
        directories: [HCHostDirectoryEntry] = [],
        hasAllowlist: Bool = false
    ) {
        self.currentPath = currentPath
        self.parentPath = parentPath
        self.directories = directories
        self.hasAllowlist = hasAllowlist
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.currentPath = try c.decodeIfPresent(String.self, forKey: .currentPath)
        self.parentPath = try c.decodeIfPresent(String.self, forKey: .parentPath)
        self.directories = try c.decodeIfPresent([HCHostDirectoryEntry].self, forKey: .directories) ?? []
        self.hasAllowlist = try c.decodeIfPresent(Bool.self, forKey: .hasAllowlist) ?? false
    }
}

public struct CreatedHostDirectory: Codable, Sendable, Equatable {
    public let path: String
    public let name: String

    public init(path: String, name: String) {
        self.path = path
        self.name = name
    }
}

// MARK: - Workspace Files & Host Working Directory API Extensions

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

    /// Reads UTF-8 text content of a workspace file (`GET /api/groups/:jid/files/content/:base64urlPath`).
    func fetchWorkspaceFileContent(
        workspaceJid: String,
        sessionId: String?,
        relativePath: String
    ) async throws -> WorkspaceFileContent {
        let encodedJid = encodePathSegment(workspaceJid)
        let encodedPath = HCBase64URL.encode(relativePath)
        var items: [URLQueryItem] = []
        if let sessionId, !sessionId.isEmpty {
            items.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        return try await request(
            "GET",
            path: "/api/groups/\(encodedJid)/files/content/\(encodedPath)",
            queryItems: items
        )
    }

    /// Saves updated UTF-8 text content back to a workspace file (`PUT /api/groups/:jid/files/content/:base64urlPath`).
    func saveWorkspaceFileContent(
        workspaceJid: String,
        sessionId: String?,
        relativePath: String,
        content: String
    ) async throws {
        struct SaveBody: Encodable { let content: String }
        struct Ack: Decodable { let success: Bool? }
        let encodedJid = encodePathSegment(workspaceJid)
        let encodedPath = HCBase64URL.encode(relativePath)
        var items: [URLQueryItem] = []
        if let sessionId, !sessionId.isEmpty {
            items.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        let _: Ack = try await request(
            "PUT",
            path: "/api/groups/\(encodedJid)/files/content/\(encodedPath)",
            queryItems: items,
            body: SaveBody(content: content)
        )
    }

    /// Downloads raw preview bytes (images, PDFs, etc.) for a workspace file (`GET /api/groups/:jid/files/preview/:base64urlPath`).
    func fetchWorkspaceFilePreviewData(
        workspaceJid: String,
        sessionId: String?,
        relativePath: String
    ) async throws -> (data: Data, contentType: String?) {
        let encodedJid = encodePathSegment(workspaceJid)
        let encodedPath = HCBase64URL.encode(relativePath)
        var items: [URLQueryItem] = []
        if let sessionId, !sessionId.isEmpty {
            items.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        return try await requestRawData(
            path: "/api/groups/\(encodedJid)/files/preview/\(encodedPath)",
            queryItems: items
        )
    }

    /// Creates a new subdirectory inside the workspace (`POST /api/groups/:jid/directories`).
    func createWorkspaceDirectory(
        workspaceJid: String,
        sessionId: String?,
        parentPath: String,
        name: String
    ) async throws {
        struct CreateDirBody: Encodable {
            let path: String
            let name: String
        }
        struct Ack: Decodable { let success: Bool? }
        let encodedJid = encodePathSegment(workspaceJid)
        var items: [URLQueryItem] = []
        if let sessionId, !sessionId.isEmpty {
            items.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        let _: Ack = try await request(
            "POST",
            path: "/api/groups/\(encodedJid)/directories",
            queryItems: items,
            body: CreateDirBody(path: parentPath, name: name)
        )
    }

    /// Deletes a file or directory inside the workspace (`DELETE /api/groups/:jid/files/:base64urlPath`).
    func deleteWorkspaceFile(
        workspaceJid: String,
        sessionId: String?,
        relativePath: String
    ) async throws {
        struct Ack: Decodable { let success: Bool? }
        let encodedJid = encodePathSegment(workspaceJid)
        let encodedPath = HCBase64URL.encode(relativePath)
        var items: [URLQueryItem] = []
        if let sessionId, !sessionId.isEmpty {
            items.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        let _: Ack = try await request(
            "DELETE",
            path: "/api/groups/\(encodedJid)/files/\(encodedPath)",
            queryItems: items
        )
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

    /// Browses selectable host directories for Host-mode workspace `custom_cwd` (`GET /api/browse/directories`).
    func browseHostDirectoryTree(path: String? = nil) async throws -> HCHostDirectoryListing {
        var items: [URLQueryItem] = []
        if let path, !path.isEmpty {
            items.append(URLQueryItem(name: "path", value: path))
        }
        return try await request("GET", path: "/api/browse/directories", queryItems: items)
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
