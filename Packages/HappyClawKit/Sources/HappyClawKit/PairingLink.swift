import Foundation

/// Parsed representation of a HappyClaw one-time QR / deep-link pairing URL
/// (modeled after Persona `PairingLink` & `PairConfirmation`, MIT).
///
/// Supported forms:
/// - `happyclaw://pair?server=https%3A%2F%2Fclaw.example.com&code=<one-time-code>`
/// - `https://claw.example.com/pair?code=<one-time-code>`
public struct HCPairingLink: Sendable, Equatable, Identifiable {
    public let serverURL: URL
    public let code: String
    public let hostDisplay: String

    public var id: String { "\(serverURL.absoluteString)#\(code)" }

    public init(serverURL: URL, code: String) {
        self.serverURL = serverURL
        self.code = code
        self.hostDisplay = Self.formatHostDisplay(serverURL)
    }

    public static func parse(_ raw: String) -> HCPairingLink? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return parse(url)
    }

    public static func parse(_ url: URL) -> HCPairingLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let items = components.queryItems ?? []
        guard let code = items.first(where: { $0.name == "code" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              code.count >= 16 else {
            return nil
        }

        let scheme = components.scheme?.lowercased() ?? ""
        if scheme == "happyclaw" {
            let host = components.host?.lowercased() ?? ""
            let path = components.path.lowercased()
            guard host == "pair" || path.hasPrefix("/pair") else { return nil }
            guard let rawServer = items.first(where: { $0.name == "server" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let serverURL = normalizedHTTPURL(rawServer) else {
                return nil
            }
            return HCPairingLink(serverURL: serverURL, code: code)
        }

        if scheme == "http" || scheme == "https" {
            if let rawServer = items.first(where: { $0.name == "server" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               let serverURL = normalizedHTTPURL(rawServer) {
                return HCPairingLink(serverURL: serverURL, code: code)
            }
            // Allow `https://host[:port]/pair?code=...` without redundant server param.
            if components.path.lowercased().hasPrefix("/pair"),
               let origin = HappyClawAPIClient.originHeader(for: url),
               let originURL = URL(string: origin) {
                return HCPairingLink(serverURL: originURL, code: code)
            }
        }
        return nil
    }

    private static func normalizedHTTPURL(_ raw: String) -> URL? {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while candidate.hasSuffix("/") { candidate.removeLast() }
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Formats `host[:port]` omitting standard 80/443 ports (matching Persona `PairConfirmation.address`).
    public static func formatHostDisplay(_ url: URL) -> String {
        guard let host = url.host, !host.isEmpty else { return url.absoluteString }
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        guard let port = url.port else { return formattedHost }
        let standardPort = url.scheme?.lowercased() == "https" ? 443 : 80
        return port == standardPort ? formattedHost : "\(formattedHost):\(port)"
    }
}

public extension HappyClawAPIClient {
    /// Exchange a one-time QR pairing code (`POST /api/auth/pair-codes/redeem`) for a signed Bearer token.
    func redeemPairingCode(
        code: String,
        deviceName: String? = nil
    ) async throws -> (user: UserPublic, sessionToken: String) {
        struct RedeemBody: Encodable {
            let code: String
            let device_name: String?
        }
        struct RedeemRaw: Decodable {
            let success: Bool?
            let user: UserPublic?
            let session_token: String?
        }

        let (raw, http): (RedeemRaw, HTTPURLResponse) = try await requestWithResponse(
            "POST",
            path: "/api/auth/pair-codes/redeem",
            body: RedeemBody(code: code, device_name: deviceName),
            authenticated: false,
            extraHeaders: ["X-HappyClaw-Client": "ios"]
        )
        guard let user = raw.user else {
            throw HappyClawAPIError.decodingError("配对响应缺少用户信息")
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
}
