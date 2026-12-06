import Foundation

public extension HappyClawAPIClient {
    static func encodedFilePath(_ path: String) -> String {
        Data(path.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    func fetchFileContent(workspaceJid: String, sessionId: String, path: String) async throws -> WorkspaceTextContent {
        try await request("GET", path: "/api/groups/\(encodePathSegment(workspaceJid))/files/content/\(Self.encodedFilePath(path))",
                          queryItems: [URLQueryItem(name: "agentId", value: sessionId)], extraHeaders: ["Cache-Control": "no-cache"])
    }
    func saveFileContent(workspaceJid: String, sessionId: String, path: String, content: String) async throws {
        struct Body: Encodable { let content: String }
        let _: EmptyJSON = try await request("PUT", path: "/api/groups/\(encodePathSegment(workspaceJid))/files/content/\(Self.encodedFilePath(path))",
            queryItems: [URLQueryItem(name: "agentId", value: sessionId)], body: Body(content: content))
    }
    func deleteWorkspaceFile(workspaceJid: String, sessionId: String, path: String) async throws {
        let _: EmptyJSON = try await request("DELETE", path: "/api/groups/\(encodePathSegment(workspaceJid))/files/\(Self.encodedFilePath(path))",
            queryItems: [URLQueryItem(name: "agentId", value: sessionId)])
    }
    func createWorkspaceDirectory(workspaceJid: String, sessionId: String, parent: String, name: String) async throws {
        struct Body: Encodable { let path: String; let name: String }
        let _: EmptyJSON = try await request("POST", path: "/api/groups/\(encodePathSegment(workspaceJid))/directories",
            queryItems: [URLQueryItem(name: "agentId", value: sessionId)], body: Body(path: parent, name: name))
    }
    func fetchGitStatus(workspaceJid: String, sessionId: String, scope: String) async throws -> GitReviewStatus {
        try await request("GET", path: "/api/groups/\(encodePathSegment(workspaceJid))/git/status",
            queryItems: [URLQueryItem(name: "agentId", value: sessionId), URLQueryItem(name: "scope", value: scope)], extraHeaders: ["Cache-Control": "no-cache"])
    }
    func fetchGitDiff(workspaceJid: String, sessionId: String, file: GitReviewFile, scope: String) async throws -> GitReviewDiff {
        var query = [URLQueryItem(name: "agentId", value: sessionId), URLQueryItem(name: "scope", value: scope), URLQueryItem(name: "path", value: file.path)]
        if let original = file.orig_path { query.append(URLQueryItem(name: "orig_path", value: original)) }
        return try await request("GET", path: "/api/groups/\(encodePathSegment(workspaceJid))/git/diff", queryItems: query, extraHeaders: ["Cache-Control": "no-cache"])
    }
}
