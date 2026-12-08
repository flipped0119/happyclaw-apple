import Foundation
import HappyClawKit

/// Single authoritative policy for normalizing, classifying, and validating HappyClaw server URLs
/// (RFC-0001 Amendment 1 §7 / N7 / R0-5.6).
///
/// Enforces a client-side transport policy that is **at least as strict as** Apple App Transport
/// Security (ATS) as configured in the iOS, macOS, and Share Extension `Info.plist` files
/// (`NSAllowsLocalNetworking = true` plus the scoped `ts.net` `NSExceptionDomains` entry),
/// replacing `HCHostClassifier` and `AppStore.normalizeServerURL`:
/// - `.https`: encrypted `https://` endpoint (permitted).
/// - `.local`: plaintext `http://` to `localhost`, unqualified single-label hostnames (e.g.
///   `mac`, `nas:3000`), `*.local`, IPv4 loopback (RFC 1122), RFC 1918 private LAN ranges,
///   RFC 3927 link-local, IPv6 loopback (`::1`), IPv6 link-local (`fe80::/10`), or non-Tailscale
///   IPv6 ULA (`fc00::/7`). Permitted by ATS via `NSAllowsLocalNetworking`.
/// - `.tailnet`: plaintext `http://` to Tailscale RFC 6598 CGNAT shared address space,
///   Tailscale IPv6 ULA (`fd7a:115c:a1e0::/48`), or Tailscale MagicDNS subdomains (`*.ts.net`).
///   Permitted by ATS via `NSAllowsLocalNetworking` and the scoped `ts.net` `NSExceptionDomains`
///   entry.
/// - `.publicPlaintext`: plaintext `http://` to public hostnames, multi-label non-`.local`
///   domains (e.g. `http://claw.example.com`, `http://nas.lan:3000`, `http://box.home.arpa`),
///   and public IP literals (e.g. `http://1.1.1.1:3000`, intentionally blocked as defense-in-depth
///   even where Apple's `NSAllowsLocalNetworking` behavior for non-private IP literals is
///   unspecified). Rejected upfront with actionable remediation guidance rather than allowing
///   unencrypted public transport or a doomed `-1022` request.
public enum ServerURLPolicy {
    /// Scoped domain suffixes configured with `NSIncludesSubdomains = true` and
    /// `NSExceptionAllowsInsecureHTTPLoads = true` across iOS, macOS, and Share Extension plists.
    /// Kept in lockstep with `Info.plist` and verified by `ci/audit_regression_test.rb`.
    public static let atsExceptionDomains: Set<String> = ["ts.net"]

    /// Shared user-facing messages sourced from `HappyClawAPIError` so diagnostics, login,
    /// saved-session migration, and Share Extension stay in exact lockstep.
    public static let invalidBaseURLMessage = HappyClawAPIError.invalidBaseURLMessage
    public static let publicPlaintextBlockedMessage = HappyClawAPIError.insecureTransportBlockedMessage
    public static let savedPlaintextMigrationMessage = HappyClawAPIError.savedPlaintextMigrationMessage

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

    /// Result of normalizing and classifying a server URL against the policy.
    public struct Evaluation: Sendable, Equatable {
        public let normalizedURLString: String
        public let url: URL
        public let host: String
        public let hostKind: HostKind
        public let classification: Classification

        /// Whether this endpoint is permitted under the ATS-hardened transport policy.
        public var isPermittedByATS: Bool {
            classification != .publicPlaintext
        }

        /// Whether plaintext HTTP to this endpoint is blocked by policy / ATS (`-1022`).
        public var isBlockedByATS: Bool {
            classification == .publicPlaintext
        }

        /// Non-nil actionable Chinese explanation when the endpoint is blocked.
        public var blockedMessage: String? {
            isBlockedByATS ? ServerURLPolicy.publicPlaintextBlockedMessage : nil
        }
    }

    /// High-level connection resolution result shared by login, probe, passkey, and pairing flows.
    public enum Resolution: Sendable, Equatable {
        case allowed(Evaluation)
        case blockedByATS(Evaluation, message: String)
        case invalid

        /// Unified user-facing error message and short toast summary for rejected URLs.
        public var failureReason: (message: String, toastSummary: String)? {
            switch self {
            case .allowed:
                return nil
            case let .blockedByATS(_, message):
                return (message, "不允许明文 HTTP 连接该地址")
            case .invalid:
                return (ServerURLPolicy.invalidBaseURLMessage, "服务器地址无效")
            }
        }
    }

    /// Outcome of validating a previously saved Keychain server URL on app launch or extension load.
    public enum SavedSessionResolution: Sendable, Equatable {
        case allowed(url: URL, normalizedURLString: String)
        case requiresMigration(prefillURL: String, message: String, isBlockedByATS: Bool)
    }

    // MARK: - URL Normalization & Evaluation

    /// Canonicalizes a user-entered or stored server URL string:
    /// - trims surrounding whitespace and redundant trailing slashes
    /// - strips embedded `user:pass@` userinfo from HTTP(S) URLs so credentials are never persisted
    /// - infers `http://` for local/tailnet hosts and `https://` for public hosts when no scheme is provided
    /// - lowercases scheme and host (preserving IPv6 `%25ZoneID` casing) while preserving port and path casing
    /// - preserves explicit non-HTTP(S) schemes without prepending `https://` (rejected by `evaluate`)
    public static func normalize(_ raw: String) -> String {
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
            // Preserve scheme prefix when no authority is present (`http://`, `https:///`)
            // so `evaluate` rejects it cleanly as missing a host.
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
            let strippedAuthority = stripUserInfo(fromAuthority: rawAuthority)
            let scheme = isLocalOrTailnetHost(strippedAuthority) ? "http" : "https"
            let bracketedAuthority = bracketBareIPv6AuthorityIfNeeded(strippedAuthority)
            candidate = "\(scheme)://\(bracketedAuthority)\(suffix)"
        }

        return canonicalizeHTTPURLString(candidate)
    }

    /// Evaluates a raw server URL string against the ATS-aligned policy.
    /// Returns `nil` when the input is empty, malformed, missing a host, or not an `http`/`https` URL.
    public static func evaluate(_ raw: String) -> Evaluation? {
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

        let hostKind = classifyHost(host)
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

        return Evaluation(
            normalizedURLString: normalized,
            url: url,
            host: host,
            hostKind: hostKind,
            classification: classification
        )
    }

    public static func classify(_ raw: String) -> Classification? {
        evaluate(raw)?.classification
    }

    public static func resolve(_ raw: String) -> Resolution {
        guard let evaluation = evaluate(raw) else { return .invalid }
        if let message = evaluation.blockedMessage {
            return .blockedByATS(evaluation, message: message)
        }
        return .allowed(evaluation)
    }

    /// Resolves a stored Keychain server URL for cold-start session restoration or Share Extension loading.
    /// Always returns the canonical, sanitized `evaluation.url` (scheme-resolved and free of embedded
    /// `user:pass@` userinfo) so the request target matches the exact URL validated by policy, and returns
    /// `.requiresMigration` for both ATS-blocked plaintext URLs and malformed stored URLs so callers
    /// always transition cleanly to `.signedOut` without stranding the UI in `.authenticating`.
    public static func resolveSavedSession(serverURL raw: String) -> SavedSessionResolution {
        switch resolve(raw) {
        case let .allowed(evaluation):
            return .allowed(
                url: evaluation.url,
                normalizedURLString: evaluation.normalizedURLString
            )
        case let .blockedByATS(evaluation, _):
            return .requiresMigration(
                prefillURL: evaluation.normalizedURLString,
                message: savedPlaintextMigrationMessage,
                isBlockedByATS: true
            )
        case .invalid:
            return .requiresMigration(
                prefillURL: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                message: invalidBaseURLMessage,
                isBlockedByATS: false
            )
        }
    }

    public static func isBlockedByATS(_ raw: String) -> Bool {
        evaluate(raw)?.isBlockedByATS ?? false
    }

    public static func isLocalOrTailnetHost(_ rawHost: String) -> Bool {
        classifyHost(rawHost) != .publicHost
    }

    // MARK: - Host Extraction & Classification

    public static func extractHost(fromRawHostPort rawHostPort: String) -> String {
        var trimmed = rawHostPort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }

        // Strip optional userinfo (`user:pass@host`) so `localhost@public.example.com`
        // cannot spoof a local host.
        trimmed = stripUserInfo(fromAuthority: trimmed)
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
        for domain in atsExceptionDomains where isSubdomain(host, of: domain) {
            return .tailnet
        }
        if let octets = parseIPv4Octets(host) {
            return classifyIPv4(octets)
        }
        if host.contains(":") {
            return classifyIPv6(host)
        }
        // Apple ATS `NSAllowsLocalNetworking` permits unqualified (single-label, dot-free)
        // hostnames such as `mac` or `nas:3000` (common on LANs and Tailscale MagicDNS).
        if isUnqualifiedLocalHostname(extracted) {
            return .local
        }
        return .publicHost
    }

    // MARK: - Private Helpers

    private static func stripUserInfo(fromAuthority authority: String) -> String {
        guard let atIdx = authority.lastIndex(of: "@") else { return authority }
        return String(authority[authority.index(after: atIdx)...])
    }

    private static func explicitSchemeRange(in value: String) -> Range<String.Index>? {
        guard let marker = value.range(of: "://") else { return nil }
        let prefix = value[..<marker.lowerBound]
        guard let first = prefix.first, first.isASCII, first.isLetter else { return nil }
        let validScheme = prefix.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
        return validScheme ? (value.startIndex ..< marker.lowerBound) : nil
    }

    private static func canonicalizeHTTPURLString(_ candidate: String) -> String {
        guard var components = URLComponents(string: candidate) else {
            return candidate
        }
        // Strip embedded credentials so user:pass@ never persists to UserDefaults or App Group storage.
        components.user = nil
        components.password = nil
        if let scheme = components.scheme {
            components.scheme = scheme.lowercased()
        }
        if let encodedHost = components.percentEncodedHost {
            // Lowercase the host/IPv6 address while preserving case-sensitive IPv6 `%25ZoneID` suffixes.
            if let zoneRange = encodedHost.range(of: "%25", options: .caseInsensitive) {
                let prefix = encodedHost[..<zoneRange.lowerBound].lowercased()
                let zoneSuffix = encodedHost[zoneRange.upperBound...]
                components.percentEncodedHost = "\(prefix)%25\(zoneSuffix)"
            } else {
                components.percentEncodedHost = encodedHost.lowercased()
            }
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
        guard !authority.hasPrefix("[") else { return authority }
        let colonCount = authority.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        guard colonCount > 1 else { return authority }
        return "[\(authority)]"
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

    /// Returns true iff `extractedHost` is a valid unqualified (dot-free) single-label DNS hostname
    /// permitted by Apple ATS `NSAllowsLocalNetworking` (e.g. `mac`, `nas`, `my-box-01`).
    /// Rejects trailing dots, multi-label names (`box.lan`), whitespace, leading/trailing hyphens,
    /// purely numeric labels (`2130706433`), and hex integer IPv4 literals (`0x7f000001`).
    private static func isUnqualifiedLocalHostname(_ extractedHost: String) -> Bool {
        guard !extractedHost.isEmpty,
              extractedHost.count <= 63,
              !extractedHost.contains("."),
              !extractedHost.hasPrefix("-"),
              !extractedHost.hasSuffix("-") else {
            return false
        }
        var hasLetter = false
        for ch in extractedHost {
            guard ch.isASCII else { return false }
            if ch.isLetter {
                hasLetter = true
            } else if !ch.isNumber && ch != "-" {
                return false
            }
        }
        guard hasLetter else { return false }
        // Reject hex-encoded IPv4 integer spoofs such as `0x7f000001`.
        if extractedHost.hasPrefix("0x") {
            let hexPart = extractedHost.dropFirst(2)
            if !hexPart.isEmpty && hexPart.allSatisfy(\.isHexDigit) {
                return false
            }
        }
        return true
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
