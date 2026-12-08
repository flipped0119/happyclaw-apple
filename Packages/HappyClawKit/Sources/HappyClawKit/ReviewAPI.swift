import Foundation

public extension HappyClawAPIClient {
    static func encodedFilePath(_ path: String) -> String {
        Data(path.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func agentQueryItems(_ sessionId: String?) -> [URLQueryItem] {
        guard let sessionId, !sessionId.isEmpty else { return [] }
        return [URLQueryItem(name: "agentId", value: sessionId)]
    }

    func fetchFileContent(workspaceJid: String, sessionId: String?, path: String) async throws -> WorkspaceTextContent {
        try await request("GET", path: "/api/groups/\(encodePathSegment(workspaceJid))/files/content/\(Self.encodedFilePath(path))",
                          queryItems: Self.agentQueryItems(sessionId), extraHeaders: ["Cache-Control": "no-cache"])
    }
    func saveFileContent(workspaceJid: String, sessionId: String?, path: String, content: String) async throws {
        struct Body: Encodable { let content: String }
        let _: EmptyJSON = try await request("PUT", path: "/api/groups/\(encodePathSegment(workspaceJid))/files/content/\(Self.encodedFilePath(path))",
            queryItems: Self.agentQueryItems(sessionId), body: Body(content: content))
    }
    func deleteWorkspaceFile(workspaceJid: String, sessionId: String?, path: String) async throws {
        let _: EmptyJSON = try await request("DELETE", path: "/api/groups/\(encodePathSegment(workspaceJid))/files/\(Self.encodedFilePath(path))",
            queryItems: Self.agentQueryItems(sessionId))
    }
    func createWorkspaceDirectory(workspaceJid: String, sessionId: String?, parent: String, name: String) async throws {
        struct Body: Encodable { let path: String; let name: String }
        let _: EmptyJSON = try await request("POST", path: "/api/groups/\(encodePathSegment(workspaceJid))/directories",
            queryItems: Self.agentQueryItems(sessionId), body: Body(path: parent, name: name))
    }
    func fetchGitStatus(workspaceJid: String, sessionId: String?, scope: String) async throws -> GitReviewStatus {
        var query = Self.agentQueryItems(sessionId)
        query.append(URLQueryItem(name: "scope", value: scope))
        return try await request("GET", path: "/api/groups/\(encodePathSegment(workspaceJid))/git/status",
            queryItems: query, extraHeaders: ["Cache-Control": "no-cache"])
    }
    func fetchGitDiff(workspaceJid: String, sessionId: String?, file: GitReviewFile, scope: String) async throws -> GitReviewDiff {
        var query = Self.agentQueryItems(sessionId)
        query.append(URLQueryItem(name: "scope", value: scope))
        query.append(URLQueryItem(name: "path", value: file.path))
        if let original = file.orig_path { query.append(URLQueryItem(name: "orig_path", value: original)) }
        return try await request("GET", path: "/api/groups/\(encodePathSegment(workspaceJid))/git/diff", queryItems: query, extraHeaders: ["Cache-Control": "no-cache"])
    }

    /// Fetch authenticated bytes; never expose the bearer token in a share URL.
    func downloadWorkspaceFile(workspaceJid: String, sessionId: String? = nil, path: String) async throws -> Data {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { throw HappyClawAPIError.invalidBaseURL }
        let basePath = components.percentEncodedPath.hasSuffix("/") ? String(components.percentEncodedPath.dropLast()) : components.percentEncodedPath
        components.percentEncodedPath = basePath + "/api/groups/\(encodePathSegment(workspaceJid))/files/download/\(Self.encodedFilePath(path))"
        if let sessionId, !sessionId.isEmpty {
            components.queryItems = [URLQueryItem(name: "agentId", value: sessionId)]
        }
        guard let url = components.url else { throw HappyClawAPIError.invalidBaseURL }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.httpShouldHandleCookies = false
        if let token = currentSessionToken() { Self.applyAuthHeader(token: token, to: &req) }
        let wire = try await Self.executeWireRequest(req, method: "GET", logTitle: "下载工作区文件", transport: transport)
        let data = wire.data, http = wire.http
        if http.statusCode == 401 { throw HappyClawAPIError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            let parsed = Self.parseErrorEnvelope(data: data, response: http, decoder: decoder)
            throw HappyClawAPIError.serverError(
                status: http.statusCode,
                message: parsed.message ?? "文件下载失败",
                code: parsed.code,
                retryAfter: parsed.retryAfter,
                extra: parsed.extra
            )
        }
        return data
    }
}
