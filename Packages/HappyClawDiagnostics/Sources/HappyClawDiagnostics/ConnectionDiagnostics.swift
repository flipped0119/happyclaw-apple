import Foundation
import HappyClawKit

// MARK: - Actionable Connection Diagnostics (Inspired by hermes-mobile & Conduit)

/// Classifies connection errors by parsed host + network error signature into clear,
/// actionable remediation guidance without misclassifying public domains containing numeric fragments.
public struct HCConnectionDiagnosticAdvice: Sendable, Equatable {
    public enum Category: String, Sendable, Equatable {
        case insecureTransportBlocked
        case pairCodeInvalid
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

    /// Structured error entry point: prefers typed `HappyClawAPIError` / `NSURLErrorDomain` code
    /// checks before falling back to string-based heuristics.
    public static func diagnose(serverURL: String, error: Error) -> HCConnectionDiagnosticAdvice {
        if case HappyClawAPIError.insecureTransportBlocked = error {
            return insecureTransportAdvice
        }
        if let apiError = error as? HappyClawAPIError {
            if apiError.knownCode == .pairCodeInvalid {
                return pairCodeInvalidAdvice
            }
            if apiError.knownCode == .pairOriginNotAllowed {
                return pairOriginNotAllowedAdvice
            }
        }
        if let urlError = error as? URLError,
           urlError.code == .appTransportSecurityRequiresSecureConnection {
            return insecureTransportAdvice
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain,
           nsError.code == NSURLErrorAppTransportSecurityRequiresSecureConnection {
            return insecureTransportAdvice
        }
        return diagnose(serverURL: serverURL, errorDescription: error.localizedDescription)
    }

    private static var insecureTransportAdvice: HCConnectionDiagnosticAdvice {
        HCConnectionDiagnosticAdvice(
            category: .insecureTransportBlocked,
            headline: "系统安全传输策略（ATS）已拦截明文 HTTP",
            actionHint: HappyClawAPIError.insecureTransportBlockedMessage
        )
    }

    private static var pairCodeInvalidAdvice: HCConnectionDiagnosticAdvice {
        HCConnectionDiagnosticAdvice(
            category: .pairCodeInvalid,
            headline: "配对码无效或已过期",
            actionHint: "配对码有效期 120 秒且仅限使用一次，改密、变更两步验证或退出登录也会使其立即失效。请在网页端「设置 → 安全 → Apple 客户端扫码配对」重新验证并生成二维码。"
        )
    }

    private static var pairOriginNotAllowedAdvice: HCConnectionDiagnosticAdvice {
        HCConnectionDiagnosticAdvice(
            category: .reverseProxyBlocked,
            headline: "服务端未允许当前访问来源生成配对码",
            actionHint: "请在服务端环境变量 CORS_ALLOWED_ORIGINS 中加入当前网页访问地址，或使用与 Host 同源的地址打开网页端再生成二维码。"
        )
    }

    public static func diagnose(serverURL: String, errorDescription: String) -> HCConnectionDiagnosticAdvice {
        let lowerErr = errorDescription.lowercased()
        let parsedHost = (URL(string: serverURL)?.host ?? URL(string: "http://\(serverURL)")?.host ?? "")
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))

        if matchesInsecureTransportMessage(errorDescription: errorDescription, lowerErr: lowerErr) {
            return insecureTransportAdvice
        }
        if lowerErr.contains("pair_origin_not_allowed") {
            return pairOriginNotAllowedAdvice
        }
        if lowerErr.contains("pair_code_invalid") || errorDescription.contains("配对码") {
            return pairCodeInvalidAdvice
        }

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

    private static func matchesInsecureTransportMessage(errorDescription: String, lowerErr: String) -> Bool {
        if errorDescription.contains(HappyClawAPIError.insecureTransportBlockedMessage)
            || errorDescription.contains(HappyClawAPIError.savedPlaintextMigrationMessage)
            || lowerErr.contains("app transport security")
            || lowerErr.contains("requires a secure connection") {
            return true
        }
        // Match structured Foundation/NSError -1022 tokens only, avoiding false positives on
        // unrelated numeric substrings such as "trace-10229".
        if lowerErr.contains("(-1022)") || lowerErr.contains("code=-1022") {
            return true
        }
        if lowerErr.contains("nsurlerrordomain"),
           lowerErr.range(of: #"(^|[^0-9])-1022([^0-9]|$)"#, options: .regularExpression) != nil {
            return true
        }
        return false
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
