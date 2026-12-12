import Foundation

/// Shared ISO-8601 formatters. Building an `ISO8601DateFormatter` costs far more than parsing with one,
/// and the class is thread-safe, so hot paths (chat rows, resync) reuse these instead of allocating.
/// `nonisolated(unsafe)` is sound only because `ISO8601DateFormatter` is documented thread-safe and these
/// instances are never reconfigured after initialisation: do not change `formatOptions` on them.
public enum HCISO8601 {
    public nonisolated(unsafe) static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    public nonisolated(unsafe) static let plain = ISO8601DateFormatter()

    /// Parses with or without fractional seconds.
    public static func date(from value: String) -> Date? {
        fractional.date(from: value) ?? plain.date(from: value)
    }
}
