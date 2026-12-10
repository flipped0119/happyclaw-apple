import Foundation

/// Lowercase hex without `String(format:)` (RFC-0003 P0-5): code-block cache keys are built in view
/// bodies, where 32 `String(format: "%02x")` calls per key showed up on long replies.
public enum HCHex {
    private static let digits = Array("0123456789abcdef".utf8)

    public static func lowercase<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.underestimatedCount * 2)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
