import Foundation

public extension HappyClawAPIError {
    /// Single authoritative user-facing messages shared across HappyClawKit, HappyClawCore,
    /// HappyClawFeatures, ConnectionDiagnostics, and ShareExtension.
    static let invalidBaseURLMessage = "服务器地址无效，请输入完整的 http(s):// 地址。"

    static let insecureTransportBlockedMessage =
        "iOS/macOS 不允许明文 http:// 连接公网地址（含公网 IP）或非 .local 域名，请改用 https://，或使用局域网 IP、单标签主机名或 Tailscale（*.ts.net）地址。"

    static let savedPlaintextMigrationMessage =
        "已保存的服务器地址使用明文 http://，当前版本已收紧系统安全传输策略（ATS）而无法直连。请改用 https://、局域网 IP、单标签主机名或 Tailscale（*.ts.net）地址后重新登录。"

    /// Maps low-level URLSession ATS rejection (`NSURLErrorAppTransportSecurityRequiresSecureConnection`, `-1022`)
    /// into a clear user-facing `HappyClawAPIError.insecureTransportBlocked` while passing all other
    /// errors through unchanged.
    static func mapTransportError(_ error: Error) -> Error {
        if let urlError = error as? URLError,
           urlError.code == .appTransportSecurityRequiresSecureConnection {
            return HappyClawAPIError.insecureTransportBlocked
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain,
           nsError.code == NSURLErrorAppTransportSecurityRequiresSecureConnection {
            return HappyClawAPIError.insecureTransportBlocked
        }
        return error
    }

    /// Maps transport errors, records an HTTP diagnostic event, and returns the mapped error for throwing.
    static func recordAndMapTransportError(
        _ error: Error,
        title: String,
        startedAt: Date,
        retried: Bool
    ) -> Error {
        let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
        if error is NonHTTPResponseError {
            HCDiagnosticSink.record(
                category: .http,
                level: .error,
                title: title,
                detail: "非 HTTP 响应",
                durationMs: elapsed
            )
            return HappyClawAPIError.serverError(status: -1, message: "无效响应", code: nil)
        }
        let mapped = mapTransportError(error)
        let detail = retried ? "重试后仍失败：\(mapped.localizedDescription)" : mapped.localizedDescription
        HCDiagnosticSink.record(
            category: .http,
            level: .error,
            title: title,
            detail: detail,
            durationMs: elapsed
        )
        return mapped
    }
}
