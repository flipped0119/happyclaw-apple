import Foundation

/// Classifies server hosts into local / private-tunnel addresses versus public hosts
/// so `normalizeServerURL` and `ServerLoginView` share one authoritative transport-security rule.
///
/// Local / private-tunnel hosts (allowed to default to `http://` without public plaintext warnings):
/// - `localhost`, `*.local`
/// - IPv4 loopback (RFC 1122), RFC 1918 private LAN ranges (Class A/B/C),
///   RFC 6598 CGNAT / Tailscale shared address space, and RFC 3927 link-local
/// - IPv6 loopback (`::1`), link-local (`fe80::/10`), and ULA / WireGuard private (`fc00::/7`)
///
/// Public hostnames and public IP literals ALWAYS default to `https://`, and explicit `http://`
/// triggers a clear plaintext warning + confirmation dialog before transmitting credentials.
public enum HCHostClassifier {
    public static func extractHost(fromRawHostPort rawHostPort: String) -> String {
        let trimmed = rawHostPort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("[") {
            if let closeIdx = trimmed.firstIndex(of: "]") {
                return String(trimmed[trimmed.index(after: trimmed.startIndex) ..< closeIdx])
            }
            return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        }
        // If there are multiple colons without brackets, treat as bare IPv6 literal.
        let colonCount = trimmed.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        if colonCount > 1 {
            return trimmed
        }
        if let colonIdx = trimmed.lastIndex(of: ":") {
            return String(trimmed[..<colonIdx])
        }
        return trimmed
    }

    public static func isLocalOrPrivateTunnelHost(_ rawHost: String) -> Bool {
        let host = extractHost(fromRawHostPort: rawHost)
        guard !host.isEmpty else { return false }

        if host == "localhost" || host.hasSuffix(".local") {
            return true
        }
        if let octets = parseIPv4Octets(host) {
            let a = octets[0]
            let b = octets[1]
            if a == 127 { return true }                            // Loopback
            if a == 10 { return true }                             // RFC 1918 Class A
            if a == 172 && (16 ... 31).contains(b) { return true } // RFC 1918 Class B
            if a == 192 && b == 168 { return true }                // RFC 1918 Class C
            if a == 100 && (64 ... 127).contains(b) { return true } // RFC 6598 CGNAT / Tailscale
            if a == 169 && b == 254 { return true }                // RFC 3927 Link-Local
            return false
        }
        if host.contains(":") {
            return isPrivateIPv6(host)
        }
        return false
    }

    private static func parseIPv4Octets(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let val = UInt8(part) else {
                return nil
            }
            octets.append(val)
        }
        return octets
    }

    private static func isPrivateIPv6(_ host: String) -> Bool {
        // Strip zone identifier if present (e.g. fe80::1%en0)
        let clean = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        if clean == "::1" || clean == "0:0:0:0:0:0:0:1" {
            return true
        }
        guard let firstGroup = clean.split(separator: ":", omittingEmptySubsequences: false).first,
              !firstGroup.isEmpty,
              let head = UInt16(firstGroup, radix: 16) else {
            return false
        }
        // ULA fc00::/7 (0xFC00...0xFDFF) & Link-local fe80::/10 (0xFE80...0xFEBF)
        if (head & 0xFE00) == 0xFC00 { return true }
        if (head & 0xFFC0) == 0xFE80 { return true }
        return false
    }
}
