import Foundation

// MARK: - Read-Only Git Review Models (Mirrors HappyClaw `src/git-review.ts`)

public struct HCGitReviewFile: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let origPath: String?
    public let status: String
    public let indexStatus: String?
    public let worktreeStatus: String?
    public let additions: Int?
    public let deletions: Int?
    public let binary: Bool

    enum CodingKeys: String, CodingKey {
        case path
        case origPath = "orig_path"
        case status
        case indexStatus = "index_status"
        case worktreeStatus = "worktree_status"
        case additions
        case deletions
        case binary
    }

    public init(
        path: String,
        origPath: String? = nil,
        status: String,
        indexStatus: String? = nil,
        worktreeStatus: String? = nil,
        additions: Int? = nil,
        deletions: Int? = nil,
        binary: Bool = false
    ) {
        self.path = path
        self.origPath = origPath
        self.status = status
        self.indexStatus = indexStatus
        self.worktreeStatus = worktreeStatus
        self.additions = additions
        self.deletions = deletions
        self.binary = binary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.path = try c.decode(String.self, forKey: .path)
        self.origPath = try c.decodeIfPresent(String.self, forKey: .origPath)
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "modified"
        self.indexStatus = try c.decodeIfPresent(String.self, forKey: .indexStatus)
        self.worktreeStatus = try c.decodeIfPresent(String.self, forKey: .worktreeStatus)
        self.additions = try c.decodeIfPresent(Int.self, forKey: .additions)
        self.deletions = try c.decodeIfPresent(Int.self, forKey: .deletions)
        self.binary = try c.decodeIfPresent(Bool.self, forKey: .binary) ?? false
    }

    public var shortStatusLetter: String {
        switch status {
        case "added": return "A"
        case "deleted": return "D"
        case "renamed": return "R"
        case "copied": return "C"
        case "untracked": return "?"
        case "conflicted": return "U"
        default: return "M"
        }
    }
}

public struct GitStatusSnapshot: Codable, Sendable, Equatable {
    public let state: String
    public let branch: String?
    public let head: String?
    public let upstream: String?
    public let ahead: Int
    public let behind: Int
    public let files: [HCGitReviewFile]
    public let totalFiles: Int
    public let truncated: Bool
    public let message: String?
    public let error: String?

    public var displayErrorMessage: String? {
        if let error, !error.isEmpty { return error }
        if let message, !message.isEmpty { return message }
        return nil
    }

    enum CodingKeys: String, CodingKey {
        case state
        case branch
        case head
        case upstream
        case ahead
        case behind
        case files
        case totalFiles = "total_files"
        case truncated
        case message
        case error
    }

    public init(
        state: String = "ok",
        branch: String? = nil,
        head: String? = nil,
        upstream: String? = nil,
        ahead: Int = 0,
        behind: Int = 0,
        files: [HCGitReviewFile] = [],
        totalFiles: Int? = nil,
        truncated: Bool = false,
        message: String? = nil,
        error: String? = nil
    ) {
        self.state = state
        self.branch = branch
        self.head = head
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.files = files
        self.totalFiles = totalFiles ?? files.count
        self.truncated = truncated
        self.message = message
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.state = try c.decodeIfPresent(String.self, forKey: .state) ?? "ok"
        self.branch = try c.decodeIfPresent(String.self, forKey: .branch)
        self.head = try c.decodeIfPresent(String.self, forKey: .head)
        self.upstream = try c.decodeIfPresent(String.self, forKey: .upstream)
        self.ahead = try c.decodeIfPresent(Int.self, forKey: .ahead) ?? 0
        self.behind = try c.decodeIfPresent(Int.self, forKey: .behind) ?? 0
        let decodedFiles = try c.decodeIfPresent([HCGitReviewFile].self, forKey: .files) ?? []
        self.files = decodedFiles
        self.totalFiles = try c.decodeIfPresent(Int.self, forKey: .totalFiles) ?? decodedFiles.count
        self.truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        self.message = try c.decodeIfPresent(String.self, forKey: .message)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

public struct GitFileDiff: Codable, Sendable, Equatable {
    public let state: String
    public let path: String
    public let origPath: String?
    public let diff: String
    public let binary: Bool
    public let truncated: Bool
    public let untracked: Bool
    public let message: String?
    public let error: String?

    public var displayErrorMessage: String? {
        if let error, !error.isEmpty { return error }
        if let message, !message.isEmpty { return message }
        return nil
    }

    enum CodingKeys: String, CodingKey {
        case state
        case path
        case origPath = "orig_path"
        case diff
        case binary
        case truncated
        case untracked
        case message
        case error
    }

    public init(
        state: String = "ok",
        path: String,
        origPath: String? = nil,
        diff: String,
        binary: Bool = false,
        truncated: Bool = false,
        untracked: Bool = false,
        message: String? = nil,
        error: String? = nil
    ) {
        self.state = state
        self.path = path
        self.origPath = origPath
        self.diff = diff
        self.binary = binary
        self.truncated = truncated
        self.untracked = untracked
        self.message = message
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.state = try c.decodeIfPresent(String.self, forKey: .state) ?? "ok"
        self.path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        self.origPath = try c.decodeIfPresent(String.self, forKey: .origPath)
        self.diff = try c.decodeIfPresent(String.self, forKey: .diff) ?? ""
        self.binary = try c.decodeIfPresent(Bool.self, forKey: .binary) ?? false
        self.truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        self.untracked = try c.decodeIfPresent(Bool.self, forKey: .untracked) ?? false
        self.message = try c.decodeIfPresent(String.self, forKey: .message)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

public extension HappyClawAPIClient {
    /// Fetches read-only Git working tree / branch status for a workspace session (`GET /api/groups/:jid/git/status`).
    func fetchGitStatus(
        workspaceJid: String,
        sessionId: String?,
        scope: String = "working"
    ) async throws -> GitStatusSnapshot {
        let encoded = encodePathSegment(workspaceJid)
        var items = [URLQueryItem(name: "scope", value: scope)]
        if let sessionId, !sessionId.isEmpty {
            items.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        return try await request("GET", path: "/api/groups/\(encoded)/git/status", queryItems: items)
    }

    /// Fetches unified diff for a single changed file (`GET /api/groups/:jid/git/diff`).
    func fetchGitFileDiff(
        workspaceJid: String,
        sessionId: String?,
        filePath: String,
        origPath: String? = nil,
        scope: String = "working"
    ) async throws -> GitFileDiff {
        let encoded = encodePathSegment(workspaceJid)
        var items = [
            URLQueryItem(name: "path", value: filePath),
            URLQueryItem(name: "scope", value: scope),
        ]
        if let sessionId, !sessionId.isEmpty {
            items.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        if let origPath, !origPath.isEmpty {
            items.append(URLQueryItem(name: "orig_path", value: origPath))
        }
        return try await request("GET", path: "/api/groups/\(encoded)/git/diff", queryItems: items)
    }
}

// MARK: - Actionable Connection Diagnostics (Inspired by hermes-mobile & Conduit)

public struct HCConnectionDiagnosticAdvice: Sendable, Equatable {
    public enum Category: String, Sendable, Equatable {
        case vpnOrTunnelOff
        case tlsCertificate
        case connectionRefused
        case dnsUnreachable
        case reverseProxyBlocked
        case timeout
        case unknown
    }

    public let category: Category
    public let headline: String
    public let actionHint: String

    public static func diagnose(serverURL: String, errorDescription: String) -> HCConnectionDiagnosticAdvice {
        let lowerErr = errorDescription.lowercased()
        let parsedHost = (URL(string: serverURL)?.host ?? URL(string: "http://\(serverURL)")?.host ?? "")
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))

        if lowerErr.contains("certificate") || lowerErr.contains("ssl") || lowerErr.contains("tls") || lowerErr.contains("-1202") || lowerErr.contains("-1200") {
            return HCConnectionDiagnosticAdvice(
                category: .tlsCertificate,
                headline: "TLS / SSL 证书不受信任或握手失败",
                actionHint: "若为自签名证书，请在系统「设置 → 通用 → 关于本机 → 证书信任设置」信任根证书，或通过 Tailscale/局域网使用 http:// 直连。"
            )
        }
        if lowerErr.contains("cannot find host") || lowerErr.contains("dns") || lowerErr.contains("-1003") {
            let looksLocal = parsedHost.hasSuffix(".local") || parsedHost.hasSuffix(".ts.net") || parsedHost.hasSuffix(".lan")
            return HCConnectionDiagnosticAdvice(
                category: .dnsUnreachable,
                headline: looksLocal ? "内网 / Tailscale 域名无法解析" : "无法解析服务器域名",
                actionHint: looksLocal
                    ? "请确认本机已开启 Tailscale / WireGuard 或已连上同一局域网 Wi-Fi，再点击重试。"
                    : "请检查域名拼写是否正确，以及当前网络 DNS 是否正常。"
            )
        }
        if lowerErr.contains("could not connect") || lowerErr.contains("connection refused") || lowerErr.contains("-1004") {
            return HCConnectionDiagnosticAdvice(
                category: .connectionRefused,
                headline: "服务器端口拒绝连接",
                actionHint: "请确认 HappyClaw 服务已启动且端口（默认 3000）监听正常；若走反向代理或隧道，请检查 Caddy/frp/Tailscale 转发状态。"
            )
        }
        if lowerErr.contains("timed out") || lowerErr.contains("timeout") || lowerErr.contains("-1001") {
            let isTunnelOrPrivate = Self.isPrivateOrTunnelHost(parsedHost)
            return HCConnectionDiagnosticAdvice(
                category: isTunnelOrPrivate ? .vpnOrTunnelOff : .timeout,
                headline: isTunnelOrPrivate ? "私网 / Tailscale 隧道连接超时" : "服务器响应超时",
                actionHint: isTunnelOrPrivate
                    ? "你填写的是内网或 Tailscale 地址，请检查 VPN / Tailscale 开关是否处于已连接状态。"
                    : "服务器未在限定时间内响应，请检查网络出口或服务端负载。"
            )
        }
        if lowerErr.contains("403") || lowerErr.contains("cloudflare") || lowerErr.contains("cf-ray") || lowerErr.contains("text/html") {
            return HCConnectionDiagnosticAdvice(
                category: .reverseProxyBlocked,
                headline: "可能被反向代理 / WAF 网关拦截",
                actionHint: "若前置了 Cloudflare Access / Authelia / 宝塔 WAF，请放行 /api/* 与 /ws 路径或使用扫码配对直连。"
            )
        }
        return HCConnectionDiagnosticAdvice(
            category: .unknown,
            headline: "无法连接到服务器",
            actionHint: "请确认地址包含正确协议与端口（公网用 https://，局域网/Tailscale 可用 http://），并检查网络连通性。"
        )
    }

    private static func isPrivateOrTunnelHost(_ host: String) -> Bool {
        if host.hasSuffix(".ts.net") || host.hasSuffix(".local") || host.hasSuffix(".lan") {
            return true
        }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        let (a, b) = (octets[0], octets[1])
        if a == 10 { return true }
        if a == 172 && (16 ... 31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 100 && (64 ... 127).contains(b) { return true } // Tailscale CGNAT
        return false
    }
}
