import Foundation

/// Privacy-safe W3C Trace Context (`traceparent`) header generator and validator.
///
/// Format per W3C Trace Context §3.2: `00-<32-hex-trace-id>-<16-hex-span-id>-01`.
/// Both identifiers are generated solely from cryptographically random bytes (rejecting all-zero
/// IDs per §3.2.2.3 / §3.2.2.4) and never encode user, device, session, or timestamp information.
public enum HCW3CTraceContext {
    public static let headerName = "traceparent"
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    public static func makeTraceParent() -> String {
        var rng = SystemRandomNumberGenerator()
        return makeTraceParent(using: &rng)
    }

    public static func makeTraceParent<G: RandomNumberGenerator>(using generator: inout G) -> String {
        let traceId = nonZeroRandomHex(byteCount: 16, using: &generator)
        let spanId = nonZeroRandomHex(byteCount: 8, using: &generator)
        return "00-\(traceId)-\(spanId)-01"
    }

    /// Validates a W3C `traceparent` header string (`00-<32 lowercase hex>-<16 lowercase hex>-<2 lowercase hex>`)
    /// and rejects all-zero `trace-id` or `span-id` per W3C Trace Context §3.2.
    public static func isValidTraceParent(_ value: String) -> Bool {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts[0] == "00",
              parts[1].count == 32,
              parts[2].count == 16,
              parts[3].count == 2 else {
            return false
        }
        guard isLowercaseHex(parts[1]),
              isLowercaseHex(parts[2]),
              isLowercaseHex(parts[3]) else {
            return false
        }
        let traceAllZero = parts[1].allSatisfy { $0 == "0" }
        let spanAllZero = parts[2].allSatisfy { $0 == "0" }
        return !traceAllZero && !spanAllZero
    }

    static func applyIfEnabled(_ enabled: Bool, to request: inout URLRequest) {
        guard enabled, request.value(forHTTPHeaderField: headerName) == nil else { return }
        request.setValue(makeTraceParent(), forHTTPHeaderField: headerName)
    }

    private static func nonZeroRandomHex<G: RandomNumberGenerator>(byteCount: Int, using generator: inout G) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        repeat {
            for i in 0 ..< byteCount {
                bytes[i] = UInt8.random(in: 0 ... 255, using: &generator)
            }
        } while bytes.allSatisfy { $0 == 0 }

        var ascii = [UInt8]()
        ascii.reserveCapacity(byteCount * 2)
        for byte in bytes {
            ascii.append(hexDigits[Int(byte >> 4)])
            ascii.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: ascii, as: UTF8.self)
    }

    private static func isLowercaseHex(_ slice: Substring) -> Bool {
        slice.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }
}

extension HappyClawAPIClient {
    var isTraceParentEnabled: Bool { enableTraceParent }

    func applyTraceParentIfEnabled(to request: inout URLRequest) {
        HCW3CTraceContext.applyIfEnabled(enableTraceParent, to: &request)
    }
}
