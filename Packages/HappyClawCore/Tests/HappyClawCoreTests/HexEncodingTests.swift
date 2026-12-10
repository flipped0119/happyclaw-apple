import CryptoKit
import Foundation
import Testing
@testable import HappyClawCore

@Suite("Hex encoding")
struct HexEncodingTests {
    @Test("Matches String(format: %02x) for every byte and for SHA-256 digests")
    func matchesFormat() {
        let all = (0...255).map { UInt8($0) }
        #expect(HCHex.lowercase(all) == all.map { String(format: "%02x", $0) }.joined())
        let digest = SHA256.hash(data: Data("func main() {}".utf8))
        #expect(HCHex.lowercase(digest) == digest.map { String(format: "%02x", $0) }.joined())
        #expect(HCHex.lowercase([UInt8]()) == "")
    }
}
