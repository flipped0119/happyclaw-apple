import Foundation

public enum HappyClawAPIError: LocalizedError, Sendable {
    case invalidBaseURL
    case unauthorized
    case serverError(status: Int, message: String, code: String?)
    case decodingError(String)
    case missingSessionToken

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "服务器地址无效，请输入完整的 http(s):// 地址。"
        case .unauthorized:
            return "登录已失效，请重新登录。"
        case let .serverError(status, message, _):
            return message.isEmpty ? "服务器返回错误 (\(status))" : message
        case let .decodingError(detail):
            return "数据解析失败：\(detail)"
        case .missingSessionToken:
            return "当前 HappyClaw 服务端尚未启用原生客户端 Bearer Token（请升级包含 Bearer 认证支持的版本）。"
        }
    }
}

public actor HappyClawAPIClient {
    public let baseURL: URL
    private var sessionToken: String?
    private let session: URLSession
    private let decoder: JSONDecoder

    public init(baseURL: URL, sessionToken: String? = nil, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.sessionToken = sessionToken
        self.session = session
        self.decoder = JSONDecoder()
    }

    public func setSessionToken(_ token: String?) {
        self.sessionToken = token
    }

    public func currentSessionToken() -> String? {
        sessionToken
    }

    // MARK: - Auth

    public func authStatus() async throws -> AuthStatusResponse {
        try await request("GET", path: "/api/auth/status", authenticated: false)
    }

    public func login(username: String, password: String) async throws -> LoginOutcome {
        struct LoginBody: Encodable {
            let username: String
            let password: String
        }
        struct LoginRaw: Decodable {
            let success: Bool?
            let user: UserPublic?
            let session_token: String?
            let mfa_required: Bool?
            let challenge: String?
        }

        let raw: LoginRaw = try await request(
            "POST",
            path: "/api/auth/login",
            body: LoginBody(username: username, password: password),
            authenticated: false,
            extraHeaders: ["X-HappyClaw-Client": "ios"]
        )

        if raw.mfa_required == true, let challenge = raw.challenge {
            return .mfaRequired(challenge: challenge)
        }
        guard let user = raw.user else {
            throw HappyClawAPIError.decodingError("缺少用户信息")
        }
        guard let token = raw.session_token, !token.isEmpty else {
            throw HappyClawAPIError.missingSessionToken
        }
        sessionToken = token
        return .authenticated(user: user, sessionToken: token)
    }

    public func verifyTwoFactor(challenge: String, code: String) async throws -> (user: UserPublic, sessionToken: String) {
        struct VerifyBody: Encodable {
            let challenge: String
            let code: String
        }
        struct VerifyRaw: Decodable {
            let user: UserPublic?
            let session_token: String?
        }

        let raw: VerifyRaw = try await request(
            "POST",
            path: "/api/auth/login/2fa",
            body: VerifyBody(challenge: challenge, code: code),
            authenticated: false,
            extraHeaders: ["X-HappyClaw-Client": "ios"]
        )
        guard let user = raw.user else {
            throw HappyClawAPIError.decodingError("缺少用户信息")
        }
        guard let token = raw.session_token, !token.isEmpty else {
            throw HappyClawAPIError.missingSessionToken
        }
        sessionToken = token
        return (user, token)
    }

    public func me() async throws -> MeResponse {
        try await request("GET", path: "/api/auth/me")
    }

    public func logout() async throws {
        let _: EmptyJSON = try await request("POST", path: "/api/auth/logout")
        sessionToken = nil
    }

    // MARK: - Workspaces & Sessions

    public func fetchWorkspaces() async throws -> [WorkspaceGroup] {
        struct RawGroup: Decodable {
            let name: String
            let folder: String
            let added_at: String?
            let interaction_mode: String?
            let work_mode: String?
            let kind: String?
            let is_home: Bool?
            let is_my_home: Bool?
            let execution_mode: String?
            let agent_profile_name: String?
            let agent_profile_avatar_emoji: String?
            let pinned_at: String?
            let lastMessageTime: String?
            let read_only: Bool?
        }
        struct GroupsEnvelope: Decodable {
            let groups: [String: RawGroup]
        }

        let envelope: GroupsEnvelope = try await request("GET", path: "/api/groups")
        return envelope.groups.map { jid, raw in
            WorkspaceGroup(
                jid: jid,
                name: raw.name,
                folder: raw.folder,
                addedAt: raw.added_at,
                interactionMode: raw.interaction_mode,
                workMode: raw.work_mode,
                kind: raw.kind,
                isHome: raw.is_home,
                isMyHome: raw.is_my_home,
                executionMode: raw.execution_mode,
                agentProfileName: raw.agent_profile_name,
                agentProfileAvatarEmoji: raw.agent_profile_avatar_emoji,
                pinnedAt: raw.pinned_at,
                lastMessageTime: raw.lastMessageTime,
                readOnly: raw.read_only
            )
        }
        .sorted { lhs, rhs in
            if (lhs.isMyHome == true) != (rhs.isMyHome == true) {
                return lhs.isMyHome == true
            }
            return (lhs.lastMessageTime ?? "") > (rhs.lastMessageTime ?? "")
        }
    }

    public func fetchSessions(workspaceJid: String) async throws -> [SessionInfo] {
        struct AgentsEnvelope: Decodable {
            let agents: [SessionInfo]
        }
        let encoded = encodePathSegment(workspaceJid)
        let envelope: AgentsEnvelope = try await request("GET", path: "/api/groups/\(encoded)/agents")
        return SessionOrdering.sort(envelope.agents)
    }

    public func createSession(workspaceJid: String, name: String? = nil) async throws -> SessionInfo {
        struct CreateBody: Encodable {
            let name: String?
        }
        struct CreateEnvelope: Decodable {
            let session: SessionInfo?
            let agent: SessionInfo?
        }
        let encoded = encodePathSegment(workspaceJid)
        let envelope: CreateEnvelope = try await request(
            "POST",
            path: "/api/groups/\(encoded)/agents",
            body: CreateBody(name: name)
        )
        guard let session = envelope.session ?? envelope.agent else {
            throw HappyClawAPIError.decodingError("新建会话响应缺少 session 字段")
        }
        return session
    }

    // MARK: - Messages & Control

    public func fetchMessages(workspaceJid: String, sessionId: String, limit: Int = 50) async throws -> [ChatMessage] {
        struct MessagesEnvelope: Decodable {
            let messages: [ChatMessage]
        }
        let encoded = encodePathSegment(workspaceJid)
        let query = [
            URLQueryItem(name: "agentId", value: sessionId),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        let envelope: MessagesEnvelope = try await request(
            "GET",
            path: "/api/groups/\(encoded)/messages",
            queryItems: query
        )
        return envelope.messages
    }

    public func sendMessage(
        workspaceJid: String,
        sessionId: String,
        content: String,
        followUpBehavior: FollowUpMode = .queue
    ) async throws -> MessageCreateResponse {
        struct SendBody: Encodable {
            let chatJid: String
            let agentId: String
            let content: String
            let followUpBehavior: String
            let clientMessageId: String
        }
        return try await request(
            "POST",
            path: "/api/messages",
            body: SendBody(
                chatJid: workspaceJid,
                agentId: sessionId,
                content: content,
                followUpBehavior: followUpBehavior.rawValue,
                clientMessageId: UUID().uuidString.lowercased()
            )
        )
    }

    public func stopSession(workspaceJid: String, sessionId: String) async throws {
        struct StopBody: Encodable { let agentId: String }
        let encoded = encodePathSegment(workspaceJid)
        let _: EmptyJSON = try await request(
            "POST",
            path: "/api/groups/\(encoded)/stop",
            body: StopBody(agentId: sessionId)
        )
    }

    public func fetchContextUsage(workspaceJid: String, sessionId: String) async throws -> ContextUsage {
        let encoded = encodePathSegment(workspaceJid)
        return try await request(
            "GET",
            path: "/api/groups/\(encoded)/context-usage",
            queryItems: [URLQueryItem(name: "agentId", value: sessionId)]
        )
    }

    public func fetchFiles(workspaceJid: String, sessionId: String, subpath: String = "") async throws -> [WorkspaceFileEntry] {
        struct FilesEnvelope: Decodable {
            let files: [WorkspaceFileEntry]?
            let entries: [WorkspaceFileEntry]?
        }
        let encoded = encodePathSegment(workspaceJid)
        var items = [URLQueryItem(name: "agentId", value: sessionId)]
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

    // MARK: - Core Request Pipeline

    private func encodePathSegment(_ raw: String) -> String {
        raw.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#:@%"))
        ) ?? raw
    }

    private func request<Response: Decodable>(
        _ method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        authenticated: Bool = true,
        extraHeaders: [String: String] = [:]
    ) async throws -> Response {
        try await request(
            method,
            path: path,
            queryItems: queryItems,
            bodyData: nil,
            authenticated: authenticated,
            extraHeaders: extraHeaders
        )
    }

    private func request<Body: Encodable, Response: Decodable>(
        _ method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Body,
        authenticated: Bool = true,
        extraHeaders: [String: String] = [:]
    ) async throws -> Response {
        let data = try JSONEncoder().encode(body)
        return try await request(
            method,
            path: path,
            queryItems: queryItems,
            bodyData: data,
            authenticated: authenticated,
            extraHeaders: extraHeaders
        )
    }

    private func request<Response: Decodable>(
        _ method: String,
        path: String,
        queryItems: [URLQueryItem],
        bodyData: Data?,
        authenticated: Bool,
        extraHeaders: [String: String]
    ) async throws -> Response {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw HappyClawAPIError.invalidBaseURL
        }
        let existingPath = components.percentEncodedPath
        let basePath = existingPath.hasSuffix("/") ? String(existingPath.dropLast()) : existingPath
        components.percentEncodedPath = basePath + path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw HappyClawAPIError.invalidBaseURL
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.timeoutInterval = 30
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("HappyClaw-iOS/0.1", forHTTPHeaderField: "User-Agent")

        if let bodyData {
            urlRequest.httpBody = bodyData
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if authenticated, let sessionToken {
            urlRequest.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        }
        for (key, value) in extraHeaders {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw HappyClawAPIError.serverError(status: -1, message: "无效响应", code: nil)
        }

        if http.statusCode == 401 {
            throw HappyClawAPIError.unauthorized
        }

        guard (200 ..< 300).contains(http.statusCode) else {
            let parsed = try? decoder.decode(APIErrorPayload.self, from: data)
            throw HappyClawAPIError.serverError(
                status: http.statusCode,
                message: parsed?.error ?? parsed?.message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
                code: parsed?.code
            )
        }

        if data.isEmpty, let empty = EmptyJSON() as? Response {
            return empty
        }
        do {
            return try decoder.decode(Response.self, from: data)
        } catch {
            throw HappyClawAPIError.decodingError(error.localizedDescription)
        }
    }
}

private struct EmptyJSON: Decodable {}

private struct APIErrorPayload: Decodable {
    let error: String?
    let message: String?
    let code: String?
}
