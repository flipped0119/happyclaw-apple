import Foundation

/// Single authoritative policy for normalizing, classifying, and validating HappyClaw server URLs
/// (RFC-0001 Amendment 1 §7 / N7 / R0-5.6).
///
/// Wraps and replaces `HCHostClassifier` and `AppStore.normalizeServerURL`, providing one canonical
/// normalization and transport-security rule shared across login, pairing, server switching, and
/// account directory hashing:
/// - `.https`: encrypted `https://` endpoint (always permitted without plaintext warning).
/// - `.local`: plaintext `http://` to `localhost`, `*.local`, IPv4 loopback (RFC 1122),
///   RFC 1918 private LAN ranges (Class A/B/C), RFC 3927 link-local, IPv6 loopback (`::1`),
///   IPv6 link-local (`fe80::/10`), or non-Tailscale IPv6 ULA (`fc00::/7`). Permitted by ATS
///   via `NSAllowsLocalNetworking`.
/// - `.tailnet`: plaintext `http://` to Tailscale RFC 6598 CGNAT shared address space,
///   Tailscale IPv6 ULA (`fd7a:115c:a1e0::/48`), or Tailscale MagicDNS subdomains (`*.ts.net`).
///   Permitted by ATS via `NSAllowsLocalNetworking` and the scoped `ts.net` `NSExceptionDomains`
///   entry.
/// - `.publicPlaintext`: plaintext `http://` to any other public host or IP literal. Blocked
///   by ATS unless explicitly exempted and requires either explicit allowlisting in
///   `plaintextPublicHosts` (empty by default per RFC-0001 Amendment 1 §11) or explicit user
///   confirmation before transmitting credentials.
public struct ServerURLPolicy: Sendable, Equatable {
    /// Host-level network locality classification, independent of URL scheme.
    public enum HostKind: String, Sendable, Equatable {
        case local
        case tailnet
        case publicHost
    }

    /// Transport-security classification of a normalized HTTP(S) server URL.
    public enum Classification: String, Sendable, Equatable {
        case https
        case local
        case tailnet
        case publicPlaintext
    }

    /// Result of normalizing and classifying a server URL against a `ServerURLPolicy`.
    public struct Evaluation: Sendable, Equatable {
        public let normalizedURLString: String
        public let url: URL
        public let host: String
        public let hostKind: HostKind
        public let classification: Classification
        public let isExplicitlyAllowlisted: Bool

        /// Whether the endpoint may be used without showing a public plaintext-HTTP warning.
        public var isAllowedWithoutWarning: Bool {
            switch classification {
            case .https, .local, .tailnet:
                return true
            case .publicPlaintext:
                return isExplicitlyAllowlisted
            }
        }

        /// Whether UI entry points must warn and require explicit confirmation before sending
        /// credentials over plaintext HTTP to a public host.
        public var requiresPlaintextConfirmation: Bool {
            classification == .publicPlaintext && !isExplicitlyAllowlisted
        }
    }

    /// Default production policy with an empty public-plaintext allowlist
    /// (RFC-0001 Amendment 1 §11 pending decision #2).
    public static let `default` = ServerURLPolicy(plaintextPublicHosts: [])

    /// Normalized lowercased public hostnames or `host:port` entries explicitly allowlisted
    /// for plaintext HTTP. Empty by default.
    public let plaintextPublicHosts: Set<String>

    public init(plaintextPublicHosts: Set<String> = []) {
        self.plaintextPublicHosts = Set(
            plaintextPublicHosts
                .map { Self.normalizeAllowlistEntry($0) }
                .filter { !$0.isEmpty }
        )
    }

    // MARK: - Static Convenience APIs

    public static func normalize(_ raw: String) -> String {
        `default`.normalize(raw)
    }

    public static func evaluate(_ raw: String) -> Evaluation? {
        `default`.evaluate(raw)
    }

    public static func classify(_ raw: String) -> Classification? {
        `default`.evaluate(raw)?.classification
    }

    public static func requiresPlaintextConfirmation(for raw: String) -> Bool {
        `default`.requiresPlaintextConfirmation(for: raw)
    }

    public static func isLocalOrTailnetHost(_ rawHost: String) -> Bool {
        classifyHost(rawHost) != .publicHost
    }

    // MARK: - Instance Policy APIs

    /// Canonicalizes a user-entered or stored server URL string:
    /// - trims surrounding whitespace and trailing slashes
    /// - infers `http://` for local/tailnet hosts and `https://` for public hosts when no scheme is provided
    /// - lowercases scheme and host while preserving port and path casing
    /// - preserves explicit non-HTTP(S) schemes without prepending `https://` (rejected by `evaluate`)
    public func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let candidate: String
        if let schemeRange = explicitSchemeRange(in: trimmed) {
            let lowerScheme = trimmed[schemeRange].lowercased()
            var remainder = String(trimmed[schemeRange.upperBound...])
            if lowerScheme != "http" && lowerScheme != "https" {
                while remainder.count > 3 && remainder.hasSuffix("/") {
                    remainder.removeLast()
                }
                return "\(lowerScheme)\(remainder)"
            }
            // If input is only `http://` or `https:///` with no authority, preserve scheme prefix
            // without stripping `://` so `evaluate` rejects it cleanly as missing a host.
            let afterDelimiter = remainder.dropFirst(3)
            if afterDelimiter.allSatisfy({ $0 == "/" }) {
                return "\(lowerScheme)://"
            }
            candidate = "\(lowerScheme)\(remainder)"
        } else {
            var bare = trimmed
            let hasQueryOrFragment = bare.contains("?") || bare.contains("#")
            if !hasQueryOrFragment {
                while bare.hasSuffix("/") {
                    bare.removeLast()
                }
            }
            guard !bare.isEmpty else { return "" }
            let authorityEnd = bare.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? bare.endIndex
            let rawAuthority = String(bare[..<authorityEnd])
            let suffix = String(bare[authorityEnd...])
            let scheme = Self.isLocalOrTailnetHost(rawAuthority) ? "http" : "https"
            let bracketedAuthority = Self.bracketBareIPv6AuthorityIfNeeded(rawAuthority)
            candidate = "\(scheme)://\(bracketedAuthority)\(suffix)"
        }

        return canonicalizeHTTPURLString(candidate)
    }

    /// Evaluates a raw server URL string against this policy.
    /// Returns `nil` when the input is empty, malformed, missing a host, or not an `http`/`https` URL.
    public func evaluate(_ raw: String) -> Evaluation? {
        let normalized = normalize(raw)
        guard !normalized.isEmpty,
              let components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host,
              !rawHost.isEmpty,
              let url = components.url else {
            return nil
        }

        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else { return nil }

        let hostKind = Self.classifyHost(host)
        let classification: Classification
        if scheme == "https" {
            classification = .https
        } else {
            switch hostKind {
            case .local:
                classification = .local
            case .tailnet:
                classification = .tailnet
            case .publicHost:
                classification = .publicPlaintext
            }
        }

        let allowlisted = classification == .publicPlaintext
            && isAllowlistedPublicPlaintext(host: host, port: components.port)

        return Evaluation(
            normalizedURLString: normalized,
            url: url,
            host: host,
            hostKind: hostKind,
            classification: classification,
            isExplicitlyAllowlisted: allowlisted
        )
    }

    public func requiresPlaintextConfirmation(for raw: String) -> Bool {
        evaluate(raw)?.requiresPlaintextConfirmation ?? false
    }

    public func isAllowlistedPublicPlaintext(host rawHost: String, port: Int?) -> Bool {
        guard !plaintextPublicHosts.isEmpty else { return false }
        let host = Self.canonicalHostForMatching(rawHost)
        guard !host.isEmpty else { return false }
        if plaintextPublicHosts.contains(host) {
            return true
        }
        let effectivePort = port ?? 80
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        return plaintextPublicHosts.contains("\(formattedHost):\(effectivePort)")
    }

    // MARK: - Host Extraction & Classification

    public static func extractHost(fromRawHostPort rawHostPort: String) -> String {
        var trimmed = rawHostPort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }

        // Strip optional userinfo (`user:pass@host`) so `localhost@public.example.com`
        // cannot spoof a local host.
        if let atIdx = trimmed.lastIndex(of: "@") {
            trimmed = String(trimmed[trimmed.index(after: atIdx)...])
        }
        guard !trimmed.isEmpty else { return "" }

        if trimmed.hasPrefix("[") {
            if let closeIdx = trimmed.firstIndex(of: "]") {
                return String(trimmed[trimmed.index(after: trimmed.startIndex) ..< closeIdx])
            }
            return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        }
        // Multiple colons without brackets denote a bare IPv6 literal.
        let colonCount = trimmed.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        if colonCount > 1 {
            return trimmed
        }
        if let colonIdx = trimmed.lastIndex(of: ":") {
            return String(trimmed[..<colonIdx])
        }
        return trimmed
    }

    public static func classifyHost(_ rawHost: String) -> HostKind {
        let extracted = extractHost(fromRawHostPort: rawHost)
        let host = canonicalHostForMatching(extracted)
        guard !host.isEmpty else { return .publicHost }

        if host == "localhost" || isSubdomain(host, of: "local") {
            return .local
        }
        if isSubdomain(host, of: "ts.net") {
            return .tailnet
        }
        if let octets = parseIPv4Octets(host) {
            return classifyIPv4(octets)
        }
        if host.contains(":") {
            return classifyIPv6(host)
        }
        return .publicHost
    }

    // MARK: - Private Helpers

    private func explicitSchemeRange(in value: String) -> Range<String.Index>? {
        guard let marker = value.range(of: "://") else { return nil }
        let prefix = value[..<marker.lowerBound]
        guard let first = prefix.first, first.isASCII, first.isLetter else { return nil }
        let validScheme = prefix.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
        return validScheme ? (value.startIndex ..< marker.lowerBound) : nil
    }

    private func canonicalizeHTTPURLString(_ candidate: String) -> String {
        guard var components = URLComponents(string: candidate) else {
            return candidate
        }
        if let scheme = components.scheme {
            components.scheme = scheme.lowercased()
        }
        if let host = components.host {
            // Preserve percent-encoded zone IDs cleanly while lowercasing the host itself.
            components.host = host.lowercased()
        }
        var result = components.string ?? candidate
        if components.query == nil && components.fragment == nil {
            while result.hasSuffix("/") {
                result.removeLast()
            }
        }
        return result
    }

    private static func bracketBareIPv6AuthorityIfNeeded(_ authority: String) -> String {
        let userInfoPrefix: String
        let hostPort: String
        if let atIdx = authority.lastIndex(of: "@") {
            let next = authority.index(after: atIdx)
            userInfoPrefix = String(authority[..<next])
            hostPort = String(authority[next...])
        } else {
            userInfoPrefix = ""
            hostPort = authority
        }
        guard !hostPort.hasPrefix("[") else { return authority }
        let colonCount = hostPort.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        guard colonCount > 1 else { return authority }
        return "\(userInfoPrefix)[\(hostPort)]"
    }

    private static func canonicalHostForMatching(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    /// Returns true iff `host` is a strict subdomain of `suffix` with valid non-empty labels
    /// (e.g. `node.tailnet.ts.net` matches `ts.net`, while bare `ts.net`, `.ts.net`, and
    /// `a..ts.net` do not).
    private static func isSubdomain(_ host: String, of suffix: String) -> Bool {
        let dottedSuffix = ".\(suffix)"
        guard host.hasSuffix(dottedSuffix) else { return false }
        let prefix = host.dropLast(dottedSuffix.count)
        guard !prefix.isEmpty else { return false }
        let labels = prefix.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { !$0.isEmpty }
    }

    private static func normalizeAllowlistEntry(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return "" }

        if let marker = trimmed.range(of: "://"),
           let components = URLComponents(string: trimmed),
           let host = components.host, !host.isEmpty {
            _ = marker
            let cleanHost = canonicalHostForMatching(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
            if let port = components.port {
                let formatted = cleanHost.contains(":") ? "[\(cleanHost)]" : cleanHost
                return "\(formatted):\(port)"
            }
            return cleanHost
        }

        // Strip any trailing path if someone passed `host:port/path`.
        let authority = trimmed.split(separator: "/", maxSplits: 1).first.map(String.init) ?? trimmed
        if authority.hasPrefix("["), let closeIdx = authority.firstIndex(of: "]") {
            let inside = canonicalHostForMatching(
                String(authority[authority.index(after: authority.startIndex) ..< closeIdx])
            )
            let afterBracket = String(authority[authority.index(after: closeIdx)...])
            if afterBracket.hasPrefix(":"), let port = Int(afterBracket.dropFirst()) {
                return "[\(inside)]:\(port)"
            }
            return inside
        }

        let colonCount = authority.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        if colonCount == 1, let colonIdx = authority.lastIndex(of: ":") {
            let host = canonicalHostForMatching(String(authority[..<colonIdx]))
            let portText = String(authority[authority.index(after: colonIdx)...])
            if let port = Int(portText) {
                return "\(host):\(port)"
            }
        }
        return canonicalHostForMatching(authority)
    }

    private static func parseIPv4Octets(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            // Reject empty segments, non-ASCII digits, and leading zeros (octal ambiguity).
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  (part.count == 1 || !part.hasPrefix("0")),
                  let val = UInt8(part) else {
                return nil
            }
            octets.append(val)
        }
        return octets
    }

    private static func classifyIPv4(_ octets: [UInt8]) -> HostKind {
        let a = octets[0]
        let b = octets[1]
        if a == 100 && (64 ... 127).contains(b) { return .tailnet } // RFC 6598 CGNAT / Tailscale
        if a == 127 { return .local }                                // RFC 1122 Loopback
        if a == 10 { return .local }                                 // RFC 1918 Class A
        if a == 172 && (16 ... 31).contains(b) { return .local }     // RFC 1918 Class B
        if a == 192 && b == 168 { return .local }                    // RFC 1918 Class C
        if a == 169 && b == 254 { return .local }                    // RFC 3927 Link-Local
        return .publicHost
    }

    private static func classifyIPv6(_ host: String) -> HostKind {
        // Strip zone identifier if present (e.g. `fe80::1%en0` or `fe80::1%25en0`).
        let clean = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        guard !clean.isEmpty else { return .publicHost }

        if isIPv6Loopback(clean) {
            return .local
        }

        let groups = clean.split(separator: ":", omittingEmptySubsequences: false)
        guard let first = groups.first, !first.isEmpty, let head = UInt16(first, radix: 16) else {
            return .publicHost
        }

        // Tailscale IPv6 ULA prefix: fd7a:115c:a1e0::/48
        if groups.count >= 3,
           !groups[1].isEmpty, !groups[2].isEmpty,
           head == 0xFD7A,
           let second = UInt16(groups[1], radix: 16), second == 0x115C,
           let third = UInt16(groups[2], radix: 16), third == 0xA1E0 {
            return .tailnet
        }

        // Generic IPv6 ULA fc00::/7 (0xFC00...0xFDFF) & Link-local fe80::/10 (0xFE80...0xFEBF)
        if (head & 0xFE00) == 0xFC00 { return .local }
        if (head & 0xFFC0) == 0xFE80 { return .local }
        return .publicHost
    }

    private static func isIPv6Loopback(_ clean: String) -> Bool {
        if clean == "::1" { return true }
        let groups = clean.split(separator: ":", omittingEmptySubsequences: false)
        guard groups.count == 8 else { return false }
        var values: [UInt16] = []
        values.reserveCapacity(8)
        for group in groups {
            guard !group.isEmpty, let parsed = UInt16(group, radix: 16) else { return false }
            values.append(parsed)
        }
        return values[0 ... 6].allSatisfy { $0 == 0 } && values[7] == 1
    }
}
