import Foundation

// MARK: - Base64URL Codec (RFC 4648 §5, used by WebAuthn / Passkeys)

public enum Base64URLCodec {
    public static func decode(_ raw: String) -> Data? {
        var normalized = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: normalized)
    }

    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Passkey (WebAuthn) Models

public struct PasskeyAllowCredential: Codable, Sendable, Equatable {
    public let id: String
    public let type: String?

    public init(id: String, type: String? = "public-key") {
        self.id = id
        self.type = type
    }
}

public struct PasskeyLoginOptions: Codable, Sendable, Equatable {
    public let challenge: String
    public let rpId: String?
    public let timeout: Int?
    public let userVerification: String?
    public let allowCredentials: [PasskeyAllowCredential]?

    public init(
        challenge: String,
        rpId: String? = nil,
        timeout: Int? = nil,
        userVerification: String? = nil,
        allowCredentials: [PasskeyAllowCredential]? = nil
    ) {
        self.challenge = challenge
        self.rpId = rpId
        self.timeout = timeout
        self.userVerification = userVerification
        self.allowCredentials = allowCredentials
    }
}

public struct PasskeyAssertionPayload: Codable, Sendable, Equatable {
    public struct AuthenticatorResponse: Codable, Sendable, Equatable {
        public let clientDataJSON: String
        public let authenticatorData: String
        public let signature: String
        public let userHandle: String?

        public init(
            clientDataJSON: String,
            authenticatorData: String,
            signature: String,
            userHandle: String?
        ) {
            self.clientDataJSON = clientDataJSON
            self.authenticatorData = authenticatorData
            self.signature = signature
            self.userHandle = userHandle
        }
    }

    public let id: String
    public let rawId: String
    public let type: String
    public let response: AuthenticatorResponse

    public init(
        id: String,
        rawId: String,
        type: String = "public-key",
        response: AuthenticatorResponse
    ) {
        self.id = id
        self.rawId = rawId
        self.type = type
        self.response = response
    }
}

// MARK: - Workflow / Subagent Snapshots (Mirrors shared/stream-event.ts)

public struct WorkflowPhaseSnapshot: Codable, Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public let index: Int
    public let title: String
    public let detail: String?

    public init(index: Int, title: String, detail: String? = nil) {
        self.index = index
        self.title = title
        self.detail = detail
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = (try? container.decodeIfPresent(Int.self, forKey: .index)) ?? 0
        title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? ""
        detail = try? container.decodeIfPresent(String.self, forKey: .detail)
    }
}

public struct WorkflowAgentSnapshot: Codable, Sendable, Equatable, Identifiable {
    public var id: String { agentId ?? "\(index)-\(label)" }
    public let index: Int
    public let label: String
    public let phaseIndex: Int?
    public let phaseTitle: String?
    public let agentId: String?
    public let model: String?
    public let state: String
    public let lastToolName: String?
    public let lastToolSummary: String?
    public let resultPreview: String?
    public let tokens: Int?
    public let toolCalls: Int?
    public let durationMs: Int?

    public init(
        index: Int,
        label: String,
        phaseIndex: Int? = nil,
        phaseTitle: String? = nil,
        agentId: String? = nil,
        model: String? = nil,
        state: String = "running",
        lastToolName: String? = nil,
        lastToolSummary: String? = nil,
        resultPreview: String? = nil,
        tokens: Int? = nil,
        toolCalls: Int? = nil,
        durationMs: Int? = nil
    ) {
        self.index = index
        self.label = label
        self.phaseIndex = phaseIndex
        self.phaseTitle = phaseTitle
        self.agentId = agentId
        self.model = model
        self.state = state
        self.lastToolName = lastToolName
        self.lastToolSummary = lastToolSummary
        self.resultPreview = resultPreview
        self.tokens = tokens
        self.toolCalls = toolCalls
        self.durationMs = durationMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = (try? container.decodeIfPresent(Int.self, forKey: .index)) ?? 0
        label = (try? container.decodeIfPresent(String.self, forKey: .label)) ?? ""
        phaseIndex = try? container.decodeIfPresent(Int.self, forKey: .phaseIndex)
        phaseTitle = try? container.decodeIfPresent(String.self, forKey: .phaseTitle)
        agentId = try? container.decodeIfPresent(String.self, forKey: .agentId)
        model = try? container.decodeIfPresent(String.self, forKey: .model)
        state = (try? container.decodeIfPresent(String.self, forKey: .state)) ?? "unknown"
        lastToolName = try? container.decodeIfPresent(String.self, forKey: .lastToolName)
        lastToolSummary = try? container.decodeIfPresent(String.self, forKey: .lastToolSummary)
        resultPreview = try? container.decodeIfPresent(String.self, forKey: .resultPreview)
        tokens = try? container.decodeIfPresent(Int.self, forKey: .tokens)
        toolCalls = try? container.decodeIfPresent(Int.self, forKey: .toolCalls)
        durationMs = try? container.decodeIfPresent(Int.self, forKey: .durationMs)
    }
}

public struct WorkflowRunSnapshot: Codable, Sendable, Equatable, Identifiable {
    public var id: String { taskId }
    public let taskId: String
    public let runId: String?
    public let workflowName: String?
    public let summary: String
    public let status: String
    public let durationMs: Int?
    public let agentCount: Int?
    public let totalTokens: Int?
    public let totalToolCalls: Int?
    public let phases: [WorkflowPhaseSnapshot]
    public let agents: [WorkflowAgentSnapshot]

    public init(
        taskId: String,
        runId: String? = nil,
        workflowName: String? = nil,
        summary: String,
        status: String = "running",
        durationMs: Int? = nil,
        agentCount: Int? = nil,
        totalTokens: Int? = nil,
        totalToolCalls: Int? = nil,
        phases: [WorkflowPhaseSnapshot] = [],
        agents: [WorkflowAgentSnapshot] = []
    ) {
        self.taskId = taskId
        self.runId = runId
        self.workflowName = workflowName
        self.summary = summary
        self.status = status
        self.durationMs = durationMs
        self.agentCount = agentCount
        self.totalTokens = totalTokens
        self.totalToolCalls = totalToolCalls
        self.phases = phases
        self.agents = agents
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try container.decode(String.self, forKey: .taskId)
        runId = try? container.decodeIfPresent(String.self, forKey: .runId)
        workflowName = try? container.decodeIfPresent(String.self, forKey: .workflowName)
        summary = (try? container.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        status = (try? container.decodeIfPresent(String.self, forKey: .status)) ?? "unknown"
        durationMs = try? container.decodeIfPresent(Int.self, forKey: .durationMs)
        agentCount = try? container.decodeIfPresent(Int.self, forKey: .agentCount)
        totalTokens = try? container.decodeIfPresent(Int.self, forKey: .totalTokens)
        totalToolCalls = try? container.decodeIfPresent(Int.self, forKey: .totalToolCalls)
        phases = (try? container.decodeIfPresent([WorkflowPhaseSnapshot].self, forKey: .phases)) ?? []
        agents = (try? container.decodeIfPresent([WorkflowAgentSnapshot].self, forKey: .agents)) ?? []
    }
}

// MARK: - APNs Push Registration Models

public struct APNsRegisteredDevice: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(deviceTokenPreview)|\(bundleId)|\(platform)|\(environment)" }
    public let deviceTokenPreview: String
    public let bundleId: String
    public let environment: String
    public let platform: String
    public let createdAt: String?
    public let lastSuccessAt: String?

    public init(
        deviceTokenPreview: String = "", bundleId: String = "", environment: String = "",
        platform: String = "ios", createdAt: String? = nil, lastSuccessAt: String? = nil
    ) {
        self.deviceTokenPreview = deviceTokenPreview
        self.bundleId = bundleId
        self.environment = environment
        self.platform = platform
        self.createdAt = createdAt
        self.lastSuccessAt = lastSuccessAt
    }

    private enum SnakeKeys: String, CodingKey {
        case device_token_preview, bundle_id, created_at, last_success_at
    }

    public init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        let snake = try decoder.container(keyedBy: SnakeKeys.self)
        deviceTokenPreview = (try? snake.decode(String.self, forKey: .device_token_preview))
            ?? (try? keys.decode(String.self, forKey: .deviceTokenPreview)) ?? ""
        bundleId = (try? snake.decode(String.self, forKey: .bundle_id))
            ?? (try? keys.decode(String.self, forKey: .bundleId)) ?? ""
        guard !deviceTokenPreview.isEmpty || !bundleId.isEmpty else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "APNs device lacks a token preview and bundle ID"
            ))
        }
        environment = (try? keys.decode(String.self, forKey: .environment)) ?? ""
        platform = (try? keys.decode(String.self, forKey: .platform)) ?? "ios"
        createdAt = (try? snake.decode(String.self, forKey: .created_at))
            ?? (try? keys.decode(String.self, forKey: .createdAt))
        lastSuccessAt = (try? snake.decode(String.self, forKey: .last_success_at))
            ?? (try? keys.decode(String.self, forKey: .lastSuccessAt))
    }
}

public struct APNsServerStatus: Codable, Sendable, Equatable {
    public let available: Bool
    public let mode: String?
    public let hidePreview: Bool
    /// A missing policy on older direct channels is not evidence that previews are visible.
    public let reportsPreviewPolicy: Bool
    public let deviceCount: Int
    public let devices: [APNsRegisteredDevice]

    public init(
        available: Bool, mode: String? = nil, hidePreview: Bool? = nil,
        deviceCount: Int? = nil, devices: [APNsRegisteredDevice] = []
    ) {
        self.available = available
        self.mode = mode
        self.hidePreview = hidePreview ?? false
        self.reportsPreviewPolicy = hidePreview != nil
        self.deviceCount = deviceCount ?? devices.count
        self.devices = devices
    }

    private enum CodingKeys: String, CodingKey {
        case available, mode, hidePreview, deviceCount, devices
    }
    private enum SnakeKeys: String, CodingKey {
        case hide_preview, device_count
    }

    public init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        let snake = try decoder.container(keyedBy: SnakeKeys.self)
        self.init(
            available: (try? keys.decode(Bool.self, forKey: .available)) ?? false,
            mode: try? keys.decode(String.self, forKey: .mode),
            hidePreview: (try? snake.decode(Bool.self, forKey: .hide_preview))
                ?? (try? keys.decode(Bool.self, forKey: .hidePreview)),
            deviceCount: (try? snake.decode(Int.self, forKey: .device_count))
                ?? (try? keys.decode(Int.self, forKey: .deviceCount)),
            devices: (try? keys.decode(ResilientArray<APNsRegisteredDevice>.self, forKey: .devices))?.elements ?? []
        )
    }

    public func encode(to encoder: Encoder) throws {
        var keys = encoder.container(keyedBy: CodingKeys.self)
        try keys.encode(available, forKey: .available)
        try keys.encodeIfPresent(mode, forKey: .mode)
        if reportsPreviewPolicy { try keys.encode(hidePreview, forKey: .hidePreview) }
        try keys.encode(deviceCount, forKey: .deviceCount)
        try keys.encode(devices, forKey: .devices)
    }
}

public struct APNsRegistrationResult: Sendable, Equatable {
    public let serverAccepted: Bool
    /// `false` when the server saved the token but has no APNs credentials/relay configured yet.
    public let serverConfigured: Bool?
    public let mode: String?
    public let hidePreview: Bool?
    public let replacedPreviousAccount: Bool?
    public let message: String

    public init(
        serverAccepted: Bool,
        serverConfigured: Bool? = nil,
        mode: String? = nil,
        hidePreview: Bool? = nil,
        replacedPreviousAccount: Bool? = nil,
        message: String
    ) {
        self.serverAccepted = serverAccepted
        self.serverConfigured = serverConfigured
        self.mode = mode
        self.hidePreview = hidePreview
        self.replacedPreviousAccount = replacedPreviousAccount
        self.message = message
    }
}

public struct APNsTestPushResult: Sendable, Equatable {
    public let delivered: Bool
    public let attempted: Int
    public let deliveredCount: Int
    public let message: String

    public init(delivered: Bool, attempted: Int = 0, deliveredCount: Int = 0, message: String) {
        self.delivered = delivered
        self.attempted = attempted
        self.deliveredCount = deliveredCount
        self.message = message
    }
}

// MARK: - HappyClawAPIClient Passkey & APNs Endpoints

extension HappyClawAPIClient {
    public func passkeyLoginOptions() async throws -> PasskeyLoginOptions {
        try await request(
            "POST",
            path: "/api/auth/passkey/login/options",
            authenticated: false,
            extraHeaders: ["X-HappyClaw-Client": "ios"]
        )
    }

    public func verifyPasskeyLogin(assertion: PasskeyAssertionPayload) async throws -> (user: UserPublic, sessionToken: String) {
        struct VerifyBody: Encodable {
            let response: PasskeyAssertionPayload
        }
        struct VerifyRaw: Decodable {
            let user: UserPublic?
            let session_token: String?
        }

        let (raw, http): (VerifyRaw, HTTPURLResponse) = try await requestWithResponse(
            "POST",
            path: "/api/auth/passkey/login",
            body: VerifyBody(response: assertion),
            authenticated: false,
            extraHeaders: ["X-HappyClaw-Client": "ios"]
        )
        guard let user = raw.user else {
            throw HappyClawAPIError.decodingError("通行密钥登录响应缺少用户信息")
        }
        let token: String
        if let bearer = raw.session_token, !bearer.isEmpty {
            token = bearer
        } else if let cookieToken = Self.extractSessionCookieToken(from: http, url: baseURL) {
            token = cookieToken
        } else {
            throw HappyClawAPIError.missingSessionToken
        }
        setSessionToken(token)
        return (user, token)
    }

    public func getAPNsStatus() async throws -> APNsServerStatus? {
        do {
            let status: APNsServerStatus = try await request(
                "GET", path: "/api/push/apns/status", extraHeaders: ["Cache-Control": "no-cache"]
            )
            return status
        } catch let error as HappyClawAPIError where Self.isRouteMissing(error) {
            return nil
        }
    }

    public func registerAPNsDeviceToken(
        _ deviceTokenHex: String,
        bundleId: String = "io.happyclaw.ios",
        environment: String = "production",
        platform: String = "ios"
    ) async -> APNsRegistrationResult {
        struct RegisterBody: Encodable {
            let device_token: String
            let bundle_id: String
            let platform: String
            let environment: String
        }
        struct RegisterResponse: Decodable {
            let success: Bool?
            let configured: Bool?
            let mode: String?
            let hide_preview: Bool?
            let replaced_previous_account: Bool?
            let hidePreview: Bool?
            let replacedPreviousAccount: Bool?
        }
        do {
            let response: RegisterResponse = try await request(
                "POST",
                path: "/api/push/apns/register",
                body: RegisterBody(
                    device_token: deviceTokenHex,
                    bundle_id: bundleId,
                    platform: platform,
                    environment: environment
                )
            )
            let hidePreview = response.hide_preview ?? response.hidePreview
            let replaced = response.replaced_previous_account ?? response.replacedPreviousAccount
            if response.success == false {
                return APNsRegistrationResult(
                    serverAccepted: false, serverConfigured: response.configured, mode: response.mode,
                    hidePreview: hidePreview, replacedPreviousAccount: replaced,
                    message: "服务端拒绝了 APNs 设备令牌注册，请重新同步。"
                )
            }
            let modeSuffix = response.mode.map { "（\($0)）" } ?? ""
            let message = response.configured == false
                ? "设备令牌已保存，但服务端尚未配置 APNs 密钥（需设置 APNS_KEY_PATH / APNS_KEY_ID / APNS_TEAM_ID 或 APNS_RELAY_URL）"
                : "APNs 设备令牌已注册到服务端\(modeSuffix)"
            return APNsRegistrationResult(
                serverAccepted: true,
                serverConfigured: response.configured,
                mode: response.mode,
                hidePreview: hidePreview,
                replacedPreviousAccount: replaced,
                message: message + (replaced == true ? "（已从旧账号改绑至当前账号）" : "")
            )
        } catch let HappyClawAPIError.serverError(status, _, _, _, _) where status == 404 || status == 405 {
            return APNsRegistrationResult(
                serverAccepted: false,
                message: "设备已获取 APNs 令牌；当前服务端尚未启用 /api/push/apns/register 路由"
            )
        } catch {
            return APNsRegistrationResult(
                serverAccepted: false,
                message: "APNs 服务端同步暂未成功：\(error.localizedDescription)"
            )
        }
    }

    public func sendTestAPNsPush() async -> APNsTestPushResult {
        struct TestResponse: Decodable {
            let success: Bool?
            let attempted: Int?
            let delivered: Int?
        }
        do {
            let res: TestResponse = try await request("POST", path: "/api/push/apns/test")
            let attempted = res.attempted ?? 0
            let delivered = res.delivered ?? 0
            if res.success == true || delivered > 0 {
                return APNsTestPushResult(
                    delivered: true,
                    attempted: attempted,
                    deliveredCount: delivered,
                    message: "已发送测试推送（送达 \(delivered)/\(max(attempted, delivered)) 台设备）"
                )
            }
            return APNsTestPushResult(
                delivered: false,
                attempted: attempted,
                deliveredCount: delivered,
                message: attempted == 0
                    ? "服务端尚未登记当前设备令牌，请先点击「重新同步 APNs 令牌」"
                    : "测试推送未送达（尝试 \(attempted) 台，成功 0 台），请检查服务端 APNs 日志"
            )
        } catch let HappyClawAPIError.serverError(status, msg, _, _, _) where status == 503 {
            return APNsTestPushResult(
                delivered: false,
                message: "服务端尚未配置 APNs 密钥：\(msg)"
            )
        } catch let HappyClawAPIError.serverError(status, _, _, _, _) where status == 429 {
            return APNsTestPushResult(
                delivered: false,
                message: "测试推送过于频繁，请 1 分钟后再试"
            )
        } catch let HappyClawAPIError.serverError(status, _, _, _, _) where status == 404 || status == 405 {
            return APNsTestPushResult(
                delivered: false,
                message: "当前服务端尚未支持 /api/push/apns/test 接口"
            )
        } catch {
            return APNsTestPushResult(
                delivered: false,
                message: "测试推送失败：\(error.localizedDescription)"
            )
        }
    }

    public func unregisterAPNsDeviceToken(_ deviceTokenHex: String) async throws {
        struct UnregisterBody: Encodable {
            let device_token: String
        }
        struct UnregisterResponse: Decodable {
            let success: Bool?
        }
        let _: UnregisterResponse = try await request(
            "POST",
            path: "/api/push/apns/unregister",
            body: UnregisterBody(device_token: deviceTokenHex)
        )
    }
}
