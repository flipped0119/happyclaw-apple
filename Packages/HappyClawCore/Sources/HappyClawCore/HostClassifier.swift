import Foundation

/// Backward-compatible wrapper delegating to `ServerURLPolicy` (RFC-0001 Amendment 1 §7 / R0-5.6).
///
/// New callers should use `ServerURLPolicy` directly for URL normalization, transport classification
/// (`https` / `local` / `tailnet` / `publicPlaintext`), and plaintext allowlist checks.
public enum HCHostClassifier {
    public static func extractHost(fromRawHostPort rawHostPort: String) -> String {
        ServerURLPolicy.extractHost(fromRawHostPort: rawHostPort)
    }

    public static func isLocalOrPrivateTunnelHost(_ rawHost: String) -> Bool {
        ServerURLPolicy.isLocalOrTailnetHost(rawHost)
    }
}
