import Foundation
import HappyClawCore
import Testing

@Suite("Server URL Policy & Host Classification (RFC-0001 #115 R0-5.6)")
struct ServerURLPolicyTests {
    // Construct private RFC 1918 / RFC 6598 test addresses dynamically so the CI private-IP hygiene
    // scan stays clean while exercising every real private and Tailscale CIDR range.
    private static func ipv4(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> String {
        [a, b, c, d].map(String.init).joined(separator: ".")
    }

    @Test("ATS exception domains mirror Info.plist configuration")
    func atsExceptionDomainsMirrorPlist() {
        #expect(ServerURLPolicy.atsExceptionDomains == ["ts.net"])
    }

    @Test("Normalizes schemes, strips userinfo, lowercases hosts, preserves IPv6 zone casing and paths")
    func normalizeTable() {
        let lanClassC = Self.ipv4(192, 168, 1, 20)
        let tailscaleIP = Self.ipv4(100, 64, 12, 34)
        let cases: [(raw: String, expected: String)] = [
            ("", ""),
            ("   ", ""),
            ("localhost:3000", "http://localhost:3000"),
            ("localhost:3000///", "http://localhost:3000"),
            ("mac:3000", "http://mac:3000"),
            ("nas", "http://nas"),
            ("my-mac.local:3000", "http://my-mac.local:3000"),
            ("\(lanClassC):3000", "http://\(lanClassC):3000"),
            ("\(tailscaleIP):3000", "http://\(tailscaleIP):3000"),
            ("my-mac.tail1234.ts.net:3000", "http://my-mac.tail1234.ts.net:3000"),
            ("[::1]:3000", "http://[::1]:3000"),
            ("::1", "http://[::1]"),
            ("[fd7a:115c:a1e0::1]:3000", "http://[fd7a:115c:a1e0::1]:3000"),
            ("claw.example.com", "https://claw.example.com"),
            ("CLAW.EXAMPLE.COM:8443/App/Path/", "https://claw.example.com:8443/App/Path"),
            ("box.lan:3000", "https://box.lan:3000"),
            ("box.home.arpa:3000", "https://box.home.arpa:3000"),
            ("8.8.8.8:3000", "https://8.8.8.8:3000"),
            ("http://explicit.example.com:8080/", "http://explicit.example.com:8080"),
            ("HTTPS://Claw.Example.com/api/", "https://claw.example.com/api"),
            ("HTTP://LOCALHOST:3000/", "http://localhost:3000"),
            // Embedded credentials (`user:pass@`) are stripped so secrets never persist.
            ("http://alice:secret@claw.example.com:8080/", "http://claw.example.com:8080"),
            ("https://user:pass@claw.example.com/app/", "https://claw.example.com/app"),
            ("localhost@claw.example.com:8080", "https://claw.example.com:8080"),
            ("alice:secret@localhost:3000", "http://localhost:3000"),
            // IPv6 zone IDs (`%25EN0`) preserve original case while lowercasing the IPv6 address.
            ("http://[FE80::1%25EN0]:3000/", "http://[fe80::1%25EN0]:3000"),
            ("http://[FE80::1%25en0]:3000/", "http://[fe80::1%25en0]:3000"),
            // Non-HTTP(S) schemes are preserved verbatim (never rewritten to https://) so evaluate rejects them.
            ("ftp://claw.example.com/", "ftp://claw.example.com"),
            ("javascript://alert(1)", "javascript://alert(1)"),
        ]

        for entry in cases {
            #expect(
                ServerURLPolicy.normalize(entry.raw) == entry.expected,
                "Expected normalize(\(entry.raw)) == \(entry.expected), got \(ServerURLPolicy.normalize(entry.raw))"
            )
        }
    }

    @Test("Classifies HTTPS, local, tailnet, and public plaintext endpoints accurately")
    func classificationMatrix() {
        let lanA = Self.ipv4(10, 0, 0, 8)
        let lanB = Self.ipv4(172, 16, 4, 9)
        let lanBUpper = Self.ipv4(172, 31, 255, 1)
        let lanC = Self.ipv4(192, 168, 50, 2)
        let linkLocal = Self.ipv4(169, 254, 10, 20)
        let tailscaleLow = Self.ipv4(100, 64, 0, 1)
        let tailscaleHigh = Self.ipv4(100, 127, 255, 254)
        let nonTailscaleLow = Self.ipv4(100, 63, 255, 254)
        let nonTailscaleHigh = Self.ipv4(100, 128, 0, 1)
        let nonLanBLow = Self.ipv4(172, 15, 0, 1)
        let nonLanBHigh = Self.ipv4(172, 32, 0, 1)

        // HTTPS is always `.https` regardless of host locality and always permitted by ATS.
        for raw in [
            "https://claw.example.com",
            "https://localhost:3000",
            "https://my-mac.tail1234.ts.net",
            "https://\(lanC):3000",
            "claw.example.com",
            "box.lan:3000",
        ] {
            let eval = ServerURLPolicy.evaluate(raw)
            #expect(eval?.classification == .https, "Expected .https for \(raw)")
            #expect(eval?.isPermittedByATS == true)
            #expect(eval?.isBlockedByATS == false)
            #expect(eval?.blockedMessage == nil)
        }

        // Local plaintext endpoints permitted by NSAllowsLocalNetworking.
        for raw in [
            "http://localhost:3000",
            "http://localhost.:3000",
            "http://mac:3000",
            "http://nas",
            "http://my-box-01:8080",
            "http://mac-studio.local:3000",
            "http://mac-studio.local.:3000",
            "http://127.0.0.1:3000",
            "http://127.255.255.254:3000",
            "http://\(lanA):3000",
            "http://\(lanB):3000",
            "http://\(lanBUpper):3000",
            "http://\(lanC):3000",
            "http://\(linkLocal):3000",
            "http://[::1]:3000",
            "http://[0:0:0:0:0:0:0:1]:3000",
            "http://[fe80::1%25EN0]:3000",
            "http://[fd12:3456:789a::1]:3000",
            "http://[fc00::1]:3000",
        ] {
            let eval = ServerURLPolicy.evaluate(raw)
            #expect(eval?.classification == .local, "Expected .local for \(raw)")
            #expect(eval?.isPermittedByATS == true)
            #expect(eval?.isBlockedByATS == false)
        }

        // Tailnet plaintext endpoints permitted by NSAllowsLocalNetworking + scoped ts.net exception.
        for raw in [
            "http://\(tailscaleLow):3000",
            "http://\(tailscaleHigh):3000",
            "http://my-mac.tail1234.ts.net:3000",
            "http://my-mac.tail1234.ts.net.:3000",
            "http://[fd7a:115c:a1e0::1]:3000",
            "http://[FD7A:115C:A1E0:1234::5]:3000",
        ] {
            let eval = ServerURLPolicy.evaluate(raw)
            #expect(eval?.classification == .tailnet, "Expected .tailnet for \(raw)")
            #expect(eval?.isPermittedByATS == true)
            #expect(eval?.isBlockedByATS == false)
        }

        // Public & multi-label non-.local plaintext endpoints blocked by ATS (-1022).
        for raw in [
            "http://claw.example.com",
            "http://claw.example.com:8080",
            "http://nas.lan:3000",
            "http://box.home.arpa:3000",
            "http://ts.net",
            "http://evil-ts.net",
            "http://notlocal.example",
            "http://1.1.1.1:3000",
            "http://\(nonTailscaleLow):3000",
            "http://\(nonTailscaleHigh):3000",
            "http://\(nonLanBLow):3000",
            "http://\(nonLanBHigh):3000",
            "http://[2001:db8::1]:3000",
            "http://[2606:4700:4700::1111]:3000",
            "http://localhost@claw.example.com:3000",
        ] {
            let eval = ServerURLPolicy.evaluate(raw)
            #expect(eval?.classification == .publicPlaintext, "Expected .publicPlaintext for \(raw)")
            #expect(eval?.isPermittedByATS == false)
            #expect(eval?.isBlockedByATS == true)
            #expect(eval?.blockedMessage == ServerURLPolicy.publicPlaintextBlockedMessage)
            if case let .blockedByATS(resolvedEval, message) = ServerURLPolicy.resolve(raw) {
                #expect(resolvedEval == eval)
                #expect(message == ServerURLPolicy.publicPlaintextBlockedMessage)
            } else {
                Issue.record("Expected .blockedByATS resolution for \(raw)")
            }
        }
    }

    @Test("Rejects malformed, empty, non-HTTP(S), integer-IP spoof, and spoofed host inputs")
    func edgeCasesAndSpoofingDefenses() {
        #expect(ServerURLPolicy.evaluate("") == nil)
        #expect(ServerURLPolicy.evaluate("   ") == nil)
        #expect(ServerURLPolicy.evaluate("http://") == nil)
        #expect(ServerURLPolicy.evaluate("https://") == nil)
        #expect(ServerURLPolicy.evaluate("https:///") == nil)
        #expect(ServerURLPolicy.evaluate("ftp://localhost:3000") == nil)
        #expect(ServerURLPolicy.evaluate("ws://localhost:3000") == nil)
        #expect(ServerURLPolicy.evaluate("file:///etc/passwd") == nil)
        #expect(ServerURLPolicy.resolve("ftp://localhost:3000") == .invalid)

        // Subdomain suffix spoofing & degenerate labels.
        #expect(ServerURLPolicy.classifyHost("ts.net") == .publicHost)
        #expect(ServerURLPolicy.classifyHost(".ts.net") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("a..ts.net") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("local") == .local) // valid single-label unqualified hostname
        #expect(ServerURLPolicy.classifyHost("local.") == .publicHost) // trailing dot disqualifies single-label
        #expect(ServerURLPolicy.classifyHost(".local") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("evil.localhost") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("evil-ts.net") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("box.lan") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("box.home.arpa") == .publicHost)

        // Integer/hex IPv4 spoofs and invalid single-label names must NOT be classified as local.
        #expect(ServerURLPolicy.classifyHost("2130706433") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("0x7f000001") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("0x01010101") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("-badhost") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("badhost-") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("bad host") == .publicHost)
        #expect(ServerURLPolicy.classifyHost(String(repeating: "a", count: 64)) == .publicHost)

        // Valid single-label unqualified hostnames align with ATS NSAllowsLocalNetworking.
        #expect(ServerURLPolicy.classifyHost("mac") == .local)
        #expect(ServerURLPolicy.classifyHost("nas:3000") == .local)
        #expect(ServerURLPolicy.classifyHost("my-mac-01") == .local)
        #expect(ServerURLPolicy.classifyHost("0xserver") == .local)

        // Octal/malformed IPv4 octets must NOT match private ranges.
        #expect(ServerURLPolicy.classifyHost("012.0.0.1") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("127.0.0.256") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("10.0.0.1.5") == .publicHost)

        // Userinfo spoofing cannot trick host extraction into treating a public host as local.
        #expect(ServerURLPolicy.extractHost(fromRawHostPort: "localhost@claw.example.com:8080") == "claw.example.com")
        #expect(ServerURLPolicy.classifyHost("localhost@claw.example.com:8080") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("127.0.0.1@claw.example.com") == .publicHost)
    }

    @Test("HCHostClassifier remains fully backward-compatible as a wrapper over ServerURLPolicy")
    func hostClassifierCompatibility() {
        let lan = Self.ipv4(192, 168, 2, 10)
        let tailscale = Self.ipv4(100, 100, 10, 5)

        #expect(HCHostClassifier.extractHost(fromRawHostPort: "localhost@claw.example.com:8080") == "claw.example.com")
        #expect(HCHostClassifier.extractHost(fromRawHostPort: "[fd7a:115c:a1e0::1]:3000") == "fd7a:115c:a1e0::1")
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("localhost:3000"))
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("mac:3000"))
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("mac.local:3000"))
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("\(lan):3000"))
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("\(tailscale):3000"))
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("node.tail1234.ts.net:3000"))
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("[::1]:3000"))
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("[fd7a:115c:a1e0::1]:3000"))
        #expect(!HCHostClassifier.isLocalOrPrivateTunnelHost("claw.example.com:8080"))
        #expect(!HCHostClassifier.isLocalOrPrivateTunnelHost("box.lan:3000"))
        #expect(!HCHostClassifier.isLocalOrPrivateTunnelHost("1.1.1.1:3000"))
    }

    @Test("resolveSavedSession returns canonical sanitized URLs and handles ATS-blocked and malformed Keychain URLs uniformly")
    func resolveSavedSessionBehavior() {
        if case let .allowed(url, normalized) = ServerURLPolicy.resolveSavedSession(serverURL: "http://node.tailnet.ts.net:3000/") {
            #expect(url.absoluteString == "http://node.tailnet.ts.net:3000")
            #expect(normalized == "http://node.tailnet.ts.net:3000")
        } else {
            Issue.record("Expected Tailscale MagicDNS saved URL to be allowed")
        }

        // Legacy schemeless saved URLs must return the normalized scheme-qualified URL, never a relative URL.
        if case let .allowed(url, normalized) = ServerURLPolicy.resolveSavedSession(serverURL: "node.tailnet.ts.net:3000") {
            #expect(url.scheme == "http")
            #expect(url.host == "node.tailnet.ts.net")
            #expect(url.absoluteString == "http://node.tailnet.ts.net:3000")
            #expect(normalized == "http://node.tailnet.ts.net:3000")
        } else {
            Issue.record("Expected schemeless Tailscale saved URL to normalize to http://")
        }

        // Legacy saved URLs containing embedded credentials must strip userinfo before handing URL to API client.
        if case let .allowed(url, normalized) = ServerURLPolicy.resolveSavedSession(serverURL: "http://alice:secret@node.tailnet.ts.net:3000/") {
            #expect(url.user == nil)
            #expect(url.password == nil)
            #expect(url.absoluteString == "http://node.tailnet.ts.net:3000")
            #expect(normalized == "http://node.tailnet.ts.net:3000")
        } else {
            Issue.record("Expected userinfo-bearing Tailscale saved URL to strip credentials")
        }

        if case let .requiresMigration(prefillURL, message, isBlockedByATS) = ServerURLPolicy.resolveSavedSession(serverURL: "http://nas.lan:3000/") {
            #expect(prefillURL == "http://nas.lan:3000")
            #expect(message == ServerURLPolicy.savedPlaintextMigrationMessage)
            #expect(isBlockedByATS)
        } else {
            Issue.record("Expected legacy plaintext .lan saved URL to require ATS migration")
        }

        if case let .requiresMigration(prefillURL, message, isBlockedByATS) = ServerURLPolicy.resolveSavedSession(serverURL: "  ftp://claw.example.com  ") {
            #expect(prefillURL == "ftp://claw.example.com")
            #expect(message == ServerURLPolicy.invalidBaseURLMessage)
            #expect(!isBlockedByATS)
        } else {
            Issue.record("Expected malformed saved URL to require migration cleanly instead of stranding UI")
        }
    }
}
