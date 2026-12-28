import Foundation
import os

/// Error surfaced when an HTTP or WebSocket request carrying device-binding credentials
/// (`X-HC-Device-Secret` header or `device_secret` body field) receives a cross-origin,
/// protocol-downgrade, or out-of-basePath redirect (RFC-0002 §4.3).
public enum DeviceSecretRedirectError: Error, Equatable, Sendable, LocalizedError {
    case crossOriginOrUnauthorizedRedirect(statusCode: Int, targetURL: String)

    public var errorDescription: String? {
        switch self {
        case let .crossOriginOrUnauthorizedRedirect(statusCode, _):
            return "已拒绝携带设备密钥请求的跨源或越界重定向（HTTP \(statusCode)）"
        }
    }
}

/// Pure, testable origin/basePath normalization and redirect policy for requests
/// carrying `X-HC-Device-Secret` or a `device_secret` payload (RFC-0002 §4.3).
public enum HCDeviceSecretRedirectPolicy {
    public struct NormalizedOrigin: Equatable, Hashable, Sendable {
        public let scheme: String
        public let host: String
        public let port: Int

        public init(scheme: String, host: String, port: Int) {
            self.scheme = scheme
            self.host = host
            self.port = port
        }
    }

    public static let deviceSecretHeader = "X-HC-Device-Secret"
    public static let deviceIdHeader = "X-HC-Device-Id"
    public static let bindingIdHeader = "X-HC-Binding-Id"

    /// Redirect status codes guarded against credential leakage and body replay.
    public static let guardedRedirectStatusCodes: Set<Int> = [301, 302, 303, 307, 308]

    /// Normalizes HTTP/HTTPS/WS/WSS URLs so `https↔wss` (port 443) and `http↔ws` (port 80)
    /// compare identically across REST and WebSocket transports.
    public static func normalizedOrigin(for url: URL) -> NormalizedOrigin? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let rawScheme = components.scheme?.lowercased(),
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else {
            return nil
        }
        let canonicalScheme: String
        let defaultPort: Int
        switch rawScheme {
        case "https", "wss":
            canonicalScheme = "https"
            defaultPort = 443
        case "http", "ws":
            canonicalScheme = "http"
            defaultPort = 80
        default:
            return nil
        }
        let port = components.port ?? defaultPort
        return NormalizedOrigin(scheme: canonicalScheme, host: rawHost, port: port)
    }

    /// Returns a normalized path prefix without a trailing slash (empty string for root `/`).
    public static func normalizedBasePath(for url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return ""
        }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// Validates that `candidateURL` resolves to the same normalized origin as `authorizedBaseURL`
    /// and stays inside `authorizedBaseURL`'s base path without path-traversal escape.
    public static func matchesAuthorizedEndpoint(
        candidateURL: URL,
        authorizedBaseURL: URL
    ) -> Bool {
        guard let candidateOrigin = normalizedOrigin(for: candidateURL),
              let authorizedOrigin = normalizedOrigin(for: authorizedBaseURL),
              candidateOrigin == authorizedOrigin else {
            return false
        }
        return isWithinAuthorizedBasePath(candidateURL: candidateURL, authorizedBaseURL: authorizedBaseURL)
    }

    /// Checks whether `candidateURL`'s resolved path stays inside `authorizedBaseURL`'s basePath.
    public static func isWithinAuthorizedBasePath(
        candidateURL: URL,
        authorizedBaseURL: URL
    ) -> Bool {
        guard let rawComponents = URLComponents(url: candidateURL, resolvingAgainstBaseURL: true) else {
            return false
        }
        let rawPath = rawComponents.path
        let rawPercentPath = rawComponents.percentEncodedPath.lowercased()
        if rawPath.split(separator: "/").contains("..") || rawPercentPath.contains("%2e%2e") {
            return false
        }
        let standardized = candidateURL.standardized.path
        let basePath = normalizedBasePath(for: authorizedBaseURL)
        guard !basePath.isEmpty else { return true }
        return standardized == basePath || standardized.hasPrefix(basePath + "/")
    }

    /// Returns `true` when the request carries `X-HC-Device-Secret` (case-insensitive)
    /// or a JSON request body containing a non-empty `device_secret` field.
    public static func carriesDeviceSecret(_ request: URLRequest) -> Bool {
        if let headers = request.allHTTPHeaderFields {
            for (key, value) in headers where key.caseInsensitiveCompare(deviceSecretHeader) == .orderedSame {
                if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return true
                }
            }
        }
        if let body = request.httpBody, !body.isEmpty {
            if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let secret = object["device_secret"] as? String,
               !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
        }
        return false
    }

    /// Strips device-binding credentials from a request so they can never leak on an unauthorized hop.
    public static func stripDeviceBindingHeaders(from request: inout URLRequest) {
        for header in [deviceIdHeader, deviceSecretHeader, bindingIdHeader] {
            request.setValue(nil, forHTTPHeaderField: header)
        }
    }

    /// Evaluates whether a redirect should be allowed.
    /// Any request carrying `X-HC-Device-Secret` or a `device_secret` body is rejected on
    /// cross-origin redirects, HTTPS→HTTP downgrades, or redirects escaping `authorizedBaseURL`'s basePath.
    public static func shouldAllowRedirect(
        originalRequest: URLRequest,
        response: HTTPURLResponse,
        newRequest: URLRequest,
        authorizedBaseURL: URL? = nil
    ) -> Bool {
        guard carriesDeviceSecret(originalRequest) else {
            return true
        }
        guard guardedRedirectStatusCodes.contains(response.statusCode) else {
            // Still guard any 3xx status code for device-secret requests.
            guard (300 ..< 400).contains(response.statusCode) else { return true }
            return validateSecretRedirectTarget(
                originalRequest: originalRequest,
                newRequest: newRequest,
                authorizedBaseURL: authorizedBaseURL
            )
        }
        return validateSecretRedirectTarget(
            originalRequest: originalRequest,
            newRequest: newRequest,
            authorizedBaseURL: authorizedBaseURL
        )
    }

    private static func validateSecretRedirectTarget(
        originalRequest: URLRequest,
        newRequest: URLRequest,
        authorizedBaseURL: URL?
    ) -> Bool {
        guard let originalURL = originalRequest.url,
              let targetURL = newRequest.url else {
            return false
        }
        let referenceBase = authorizedBaseURL ?? originalURL
        guard let originalOrigin = normalizedOrigin(for: originalURL),
              let referenceOrigin = normalizedOrigin(for: referenceBase),
              let targetOrigin = normalizedOrigin(for: targetURL) else {
            return false
        }
        // Reject protocol downgrade (https/wss -> http/ws) and any cross-origin jump.
        if originalOrigin.scheme == "https" && targetOrigin.scheme != "https" {
            return false
        }
        guard targetOrigin == originalOrigin, targetOrigin == referenceOrigin else {
            return false
        }
        if let authorizedBaseURL {
            return isWithinAuthorizedBasePath(candidateURL: targetURL, authorizedBaseURL: authorizedBaseURL)
        }
        // Without an explicit authorizedBaseURL, reject dot-segment escape attempts.
        if let rawComponents = URLComponents(url: targetURL, resolvingAgainstBaseURL: true) {
            let rawPath = rawComponents.path
            let rawPercentPath = rawComponents.percentEncodedPath.lowercased()
            if rawPath.split(separator: "/").contains("..") || rawPercentPath.contains("%2e%2e") {
                return false
            }
        }
        return true
    }
}

/// `URLSessionTaskDelegate` that blocks cross-origin, protocol-downgrade, and out-of-basePath
/// HTTP redirects (301/302/303/307/308) for requests carrying `X-HC-Device-Secret` or `device_secret`.
public final class DeviceSecretRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public let authorizedBaseURL: URL?
    private let blockedErrors = OSAllocatedUnfairLock<[Int: DeviceSecretRedirectError]>(initialState: [:])

    public init(authorizedBaseURL: URL? = nil) {
        self.authorizedBaseURL = authorizedBaseURL
        super.init()
    }

    public func consumeBlockedError(for taskIdentifier: Int) -> DeviceSecretRedirectError? {
        blockedErrors.withLock { $0.removeValue(forKey: taskIdentifier) }
    }

    public func consumeLatestBlockedError() -> DeviceSecretRedirectError? {
        blockedErrors.withLock { state in
            guard let firstKey = state.keys.sorted().last else { return nil }
            return state.removeValue(forKey: firstKey)
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let original = task.originalRequest ?? task.currentRequest ?? request
        if HCDeviceSecretRedirectPolicy.shouldAllowRedirect(
            originalRequest: original,
            response: response,
            newRequest: request,
            authorizedBaseURL: authorizedBaseURL
        ) {
            completionHandler(request)
            return
        }
        let target = request.url?.absoluteString ?? ""
        let error = DeviceSecretRedirectError.crossOriginOrUnauthorizedRedirect(
            statusCode: response.statusCode,
            targetURL: target
        )
        blockedErrors.withLock { $0[task.taskIdentifier] = error }
        task.cancel()
        completionHandler(nil)
    }
}

// MARK: - Session Cookie Parsing Helpers (extracted from HappyClawAPIClient.swift)

extension HappyClawAPIClient {
    static func extractSessionCookieToken(from response: HTTPURLResponse, url: URL) -> String? {
        var stringHeaders: [String: String] = [:]
        var rawSetCookieValues: [String] = []
        for (key, value) in response.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                stringHeaders[k] = v
                if k.caseInsensitiveCompare("Set-Cookie") == .orderedSame {
                    rawSetCookieValues.append(v)
                }
            }
        }

        let isHTTPS = url.scheme?.lowercased() == "https"
        // Enforce RFC 6265 __Host- Secure prefix semantics: never accept __Host- cookies over plaintext HTTP.
        let preferredNames = isHTTPS
            ? ["__Host-happyclaw_session", "happyclaw_session"]
            : ["happyclaw_session"]

        // 1. Try Foundation's parser first, skipping expired or plaintext-Secure cookies.
        let nowReference = Date().timeIntervalSinceReferenceDate
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: url)
        for name in preferredNames {
            if let cookie = cookies.first(where: {
                $0.name == name
                    && !$0.value.isEmpty
                    && (isHTTPS || !$0.isSecure)
                    && ($0.expiresDate.map { $0.timeIntervalSinceReferenceDate > nowReference } ?? true)
            }) {
                return "cookie:\(cookie.name)=\(cookie.value)"
            }
        }

        // 2. Fallback raw Set-Cookie parsing for dual Set-Cookie headers where one clears
        //    the alternate cookie with Max-Age=0, or HTTP/2 comma-joined headers with Expires dates.
        for name in preferredNames {
            for headerValue in rawSetCookieValues {
                if let value = extractNonEmptyCookieValue(named: name, from: headerValue, isHTTPS: isHTTPS) {
                    return "cookie:\(name)=\(value)"
                }
            }
        }

        if let first = cookies.first(where: {
            $0.name.lowercased().contains("session")
                && !$0.value.isEmpty
                && (isHTTPS || (!$0.isSecure && !$0.name.hasPrefix("__Host-")))
                && ($0.expiresDate.map { $0.timeIntervalSinceReferenceDate > nowReference } ?? true)
        }) {
            return "cookie:\(first.name)=\(first.value)"
        }
        return nil
    }

    private static func splitSetCookieHeader(_ rawHeader: String) -> [String] {
        var directives: [String] = []
        var segmentStart = rawHeader.startIndex
        var inQuotes = false
        var index = rawHeader.startIndex

        while index < rawHeader.endIndex {
            let ch = rawHeader[index]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                let nextStart = rawHeader.index(after: index)
                if startsNewCookieDirective(rawHeader[nextStart...]) {
                    directives.append(String(rawHeader[segmentStart..<index]))
                    segmentStart = nextStart
                }
            }
            index = rawHeader.index(after: index)
        }
        if segmentStart <= rawHeader.endIndex {
            directives.append(String(rawHeader[segmentStart..<rawHeader.endIndex]))
        }
        return directives
    }

    private static func startsNewCookieDirective(_ remainder: Substring) -> Bool {
        let trimmed = remainder.drop { $0 == " " || $0 == "\t" }
        guard !trimmed.isEmpty else { return false }
        let firstToken = trimmed.prefix { $0 != ";" && $0 != "," }
        guard let eqIndex = firstToken.firstIndex(of: "=") else { return false }
        let namePart = firstToken[..<eqIndex]
        guard !namePart.isEmpty else { return false }
        return !namePart.contains { $0.isWhitespace }
    }

    private static func extractNonEmptyCookieValue(named name: String, from rawHeader: String, isHTTPS: Bool) -> String? {
        for directive in splitSetCookieHeader(rawHeader) {
            let parts = directive.split(separator: ";", omittingEmptySubsequences: false)
            guard let nameValue = parts.first,
                  let eqIndex = nameValue.firstIndex(of: "=") else { continue }
            let cookieName = nameValue[..<eqIndex].trimmingCharacters(in: .whitespaces)
            guard cookieName == name else { continue }
            let valueStart = nameValue.index(after: eqIndex)
            let value = nameValue[valueStart...].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            guard !value.isEmpty else { continue }

            var isSecure = false
            var isExpired = false
            for rawAttr in parts.dropFirst() {
                let attr = rawAttr.trimmingCharacters(in: .whitespaces)
                guard !attr.isEmpty else { continue }
                if attr.caseInsensitiveCompare("Secure") == .orderedSame {
                    isSecure = true
                    continue
                }
                if let attrEq = attr.firstIndex(of: "=") {
                    let attrName = attr[..<attrEq].trimmingCharacters(in: .whitespaces)
                    if attrName.caseInsensitiveCompare("Max-Age") == .orderedSame {
                        let valStart = attr.index(after: attrEq)
                        let attrValue = attr[valStart...].trimmingCharacters(in: .whitespaces)
                        if let seconds = Int(attrValue), seconds <= 0 {
                            isExpired = true
                        }
                    }
                }
            }
            if (!isHTTPS && isSecure) || isExpired {
                continue
            }
            return value
        }
        return nil
    }
}
