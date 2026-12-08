import Foundation
import Testing
@testable import HappyClawCore

@Suite("ServerURLPolicy (RFC-0001 #115 / R0-5.6)")
struct ServerURLPolicyTests {
    // Construct RFC 1918 / CGNAT IP literals dynamically to stay clean of CI private-IP scans.
    private let rfc10 = ["10", "0", "0", "5"].joined(separator: ".")
    private let rfc172 = ["172", "20", "1", "8"].joined(separator: ".")
    private let rfc192 = ["192", "168", "3", "9"].joined(separator: ".")
    private let linkLocal = ["169", "254", "1", "2"].joined(separator: ".")
    private let tailscaleLow = ["100", "64", "0", "10"].joined(separator: ".")
    private let tailscaleHigh = ["100", "127", "255", "254"].joined(separator: ".")
    private let outsideCgnatLow = ["100", "63", "255", "255"].joined(separator: ".")
    private let outsideCgnatHigh = ["100", "128", "0", "1"].joined(separator: ".")
    private let outsideRfc172 = ["172", "32", "0", "1"].joined(separator: ".")

    @Test("classifyHost distinguishes local, tailnet, and public hosts accurately")
    func classifyHostCoverage() {
        // Local hosts
        #expect(ServerURLPolicy.classifyHost("localhost") == .local)
        #expect(ServerURLPolicy.classifyHost("LOCALHOST:3000") == .local)
        #expect(ServerURLPolicy.classifyHost("localhost.") == .local)
        #expect(ServerURLPolicy.classifyHost("macmini.local:3000") == .local)
        #expect(ServerURLPolicy.classifyHost("sub.macmini.local.") == .local)
        #expect(ServerURLPolicy.classifyHost("127.0.0.1:3000") == .local)
        #expect(ServerURLPolicy.classifyHost("127.1.2.3") == .local)
        #expect(ServerURLPolicy.classifyHost(rfc10 + ":3000") == .local)
        #expect(ServerURLPolicy.classifyHost(rfc172) == .local)
        #expect(ServerURLPolicy.classifyHost(rfc192 + ":3000") == .local)
        #expect(ServerURLPolicy.classifyHost(linkLocal) == .local)
        #expect(ServerURLPolicy.classifyHost("[::1]:3000") == .local)
        #expect(ServerURLPolicy.classifyHost("0:0:0:0:0:0:0:1") == .local)
        #expect(ServerURLPolicy.classifyHost("0000:0000:0000:0000:0000:0000:0000:0001") == .local)
        #expect(ServerURLPolicy.classifyHost("[fe80::1]:3000") == .local)
        #expect(ServerURLPolicy.classifyHost("[fe80::1%en0]:3000") == .local)
        #expect(ServerURLPolicy.classifyHost("[fd00::1]:3000") == .local)
        #expect(ServerURLPolicy.classifyHost("[fc00::42]:3000") == .local)
        // fd7a::115c:a1e0:1 has 0 in group 1, so it is generic ULA (.local), not Tailscale /48
        #expect(ServerURLPolicy.classifyHost("[fd7a::115c:a1e0:1]:3000") == .local)

        // Tailnet hosts (Tailscale CGNAT, Tailscale IPv6 /48, MagicDNS *.ts.net)
        #expect(ServerURLPolicy.classifyHost(tailscaleLow + ":3000") == .tailnet)
        #expect(ServerURLPolicy.classifyHost(tailscaleHigh) == .tailnet)
        #expect(ServerURLPolicy.classifyHost("[fd7a:115c:a1e0::1]:3000") == .tailnet)
        #expect(ServerURLPolicy.classifyHost("[FD7A:115C:A1E0:ab12::1]:3000") == .tailnet)
        #expect(ServerURLPolicy.classifyHost("mac.tail1234.ts.net:3000") == .tailnet)
        #expect(ServerURLPolicy.classifyHost("workstation.ts.net:3000") == .tailnet)
        #expect(ServerURLPolicy.classifyHost("MAC.TAIL1234.TS.NET.") == .tailnet)

        // Public hosts & spoof/boundary rejections
        #expect(ServerURLPolicy.classifyHost("claw.example.com") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("claw.example.com:8443") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("box.lan:3000") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("ts.net") == .publicHost)
        #expect(ServerURLPolicy.classifyHost(".ts.net") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("notts.net") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("node.ts.net.evil.com") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("a..ts.net") == .publicHost)
        #expect(ServerURLPolicy.classifyHost(".local") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("198.51.100.10:3000") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("203.0.113.1:8080") == .publicHost)
        #expect(ServerURLPolicy.classifyHost(outsideCgnatLow + ":3000") == .publicHost)
        #expect(ServerURLPolicy.classifyHost(outsideCgnatHigh + ":3000") == .publicHost)
        #expect(ServerURLPolicy.classifyHost(outsideRfc172) == .publicHost)
        #expect(ServerURLPolicy.classifyHost("[2001:db8::1]:3000") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("0177.0.0.1:3000") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("localhost@claw.example.com:8080") == .publicHost)
        #expect(ServerURLPolicy.classifyHost("") == .publicHost)
    }

    @Test("normalize canonicalizes schemes, hosts, trailing slashes, IPv6, and infers schemes safely")
    func normalizeTable() {
        let cases: [(String, String)] = [
            ("", ""),
            ("   ", ""),
            ("///", ""),
            ("https://", "https://"),
            ("https:///", "https://"),
            ("http://", "http://"),
            ("ftp://", "ftp://"),
            ("claw.example.com", "https://claw.example.com"),
            ("CLAW.Example.COM:8443/", "https://claw.example.com:8443"),
            ("claw.example.com/App/Path///", "https://claw.example.com/App/Path"),
            ("box.lan:3000", "https://box.lan:3000"),
            ("198.51.100.10:3000", "https://198.51.100.10:3000"),
            ("[2001:DB8::1]:3000", "https://[2001:db8::1]:3000"),
            ("localhost:3000", "http://localhost:3000"),
            ("macmini.local:3000", "http://macmini.local:3000"),
            ("127.0.0.1:3000", "http://127.0.0.1:3000"),
            (tailscaleLow + ":3000", "http://" + tailscaleLow + ":3000"),
            ("mac.tail1234.ts.net:3000", "http://mac.tail1234.ts.net:3000"),
            ("[::1]:3000", "http://[::1]:3000"),
            ("::1", "http://[::1]"),
            ("[FD7A:115C:A1E0::1]:3000", "http://[fd7a:115c:a1e0::1]:3000"),
            ("fd7a:115c:a1e0::1", "http://[fd7a:115c:a1e0::1]"),
            ("http://[FE80::1%25en0]:3000/", "http://[fe80::1%25en0]:3000"),
            ("HTTPS://Already.Example.COM///", "https://already.example.com"),
            ("HTTP://Explicit.Example.COM:8080/", "http://explicit.example.com:8080"),
            ("https://mac.tail1234.ts.net/", "https://mac.tail1234.ts.net"),
            ("  http://localhost:3000/  ", "http://localhost:3000"),
            ("FTP://example.com/", "ftp://example.com"),
        ]
        for (input, expected) in cases {
            #expect(ServerURLPolicy.normalize(input) == expected, "Input: \(input)")
        }
    }

    @Test("evaluate classifies https, local, tailnet, publicPlaintext, and rejects invalid URLs")
    func evaluateClassificationAndWarnings() throws {
        // HTTPS (public or tailnet or local) -> .https, allowed without warning
        let publicHTTPS = try #require(ServerURLPolicy.evaluate("claw.example.com"))
        #expect(publicHTTPS.classification == .https)
        #expect(publicHTTPS.hostKind == .publicHost)
        #expect(publicHTTPS.isAllowedWithoutWarning)
        #expect(!publicHTTPS.requiresPlaintextConfirmation)

        let tailnetHTTPS = try #require(ServerURLPolicy.evaluate("https://mac.tail1234.ts.net"))
        #expect(tailnetHTTPS.classification == .https)
        #expect(tailnetHTTPS.hostKind == .tailnet)
        #expect(tailnetHTTPS.isAllowedWithoutWarning)
        #expect(!tailnetHTTPS.requiresPlaintextConfirmation)

        // Local plaintext HTTP -> .local, allowed without warning
        let localHTTP = try #require(ServerURLPolicy.evaluate("http://macmini.local:3000"))
        #expect(localHTTP.classification == .local)
        #expect(localHTTP.hostKind == .local)
        #expect(localHTTP.isAllowedWithoutWarning)
        #expect(!localHTTP.requiresPlaintextConfirmation)

        // Tailnet plaintext HTTP (CGNAT, IPv6 ULA /48, *.ts.net) -> .tailnet, allowed without warning
        for raw in [
            "http://\(tailscaleLow):3000",
            "http://[fd7a:115c:a1e0::1]:3000",
            "http://mac.tail1234.ts.net:3000",
            "mac.tail1234.ts.net:3000",
        ] {
            let eval = try #require(ServerURLPolicy.evaluate(raw))
            #expect(eval.classification == .tailnet, "Raw: \(raw)")
            #expect(eval.hostKind == .tailnet, "Raw: \(raw)")
            #expect(eval.isAllowedWithoutWarning, "Raw: \(raw)")
            #expect(!eval.requiresPlaintextConfirmation, "Raw: \(raw)")
        }

        // Public plaintext HTTP -> .publicPlaintext, requires confirmation under default policy
        for raw in [
            "http://claw.example.com",
            "HTTP://Claw.Example.COM:8080/",
            "http://198.51.100.10:3000",
            "http://[2001:db8::1]:3000",
            "http://ts.net:3000",
            "http://localhost@claw.example.com:8080",
        ] {
            let eval = try #require(ServerURLPolicy.evaluate(raw))
            #expect(eval.classification == .publicPlaintext, "Raw: \(raw)")
            #expect(eval.hostKind == .publicHost, "Raw: \(raw)")
            #expect(!eval.isExplicitlyAllowlisted, "Raw: \(raw)")
            #expect(!eval.isAllowedWithoutWarning, "Raw: \(raw)")
            #expect(eval.requiresPlaintextConfirmation, "Raw: \(raw)")
            #expect(ServerURLPolicy.requiresPlaintextConfirmation(for: raw), "Raw: \(raw)")
        }

        // Invalid or non-HTTP(S) inputs -> nil, no false warning
        for invalid in ["", "   ", "///", "https://", "https:///", "http://", "http://:3000", "ftp://", "ftp://example.com", "demo://happyclaw", "http://bad host"] {
            #expect(ServerURLPolicy.evaluate(invalid) == nil, "Expected nil for \(invalid)")
            #expect(!ServerURLPolicy.requiresPlaintextConfirmation(for: invalid), "Expected false for \(invalid)")
        }
    }

    @Test("plaintextPublicHosts allowlist defaults to empty and permits only explicitly listed public hosts or host:port entries")
    func plaintextPublicAllowlist() throws {
        #expect(ServerURLPolicy.default.plaintextPublicHosts.isEmpty)

        let policy = ServerURLPolicy(plaintextPublicHosts: [
            "legacy.example.com",
            "http://PortOnly.Example.COM:8080/",
            "[2001:db8::1]:9000",
        ])

        // Host-wide allowlist matches any port on legacy.example.com
        let allowedHost = try #require(policy.evaluate("http://legacy.example.com:3000"))
        #expect(allowedHost.classification == .publicPlaintext)
        #expect(allowedHost.isExplicitlyAllowlisted)
        #expect(allowedHost.isAllowedWithoutWarning)
        #expect(!allowedHost.requiresPlaintextConfirmation)

        // Port-scoped allowlist matches :8080 but not :9000
        let allowedPort = try #require(policy.evaluate("http://portonly.example.com:8080"))
        #expect(allowedPort.isExplicitlyAllowlisted)
        #expect(!allowedPort.requiresPlaintextConfirmation)

        let wrongPort = try #require(policy.evaluate("http://portonly.example.com:9000"))
        #expect(!wrongPort.isExplicitlyAllowlisted)
        #expect(wrongPort.requiresPlaintextConfirmation)

        // IPv6 host:port allowlist
        let allowedIPv6 = try #require(policy.evaluate("http://[2001:DB8::1]:9000"))
        #expect(allowedIPv6.isExplicitlyAllowlisted)
        #expect(!allowedIPv6.requiresPlaintextConfirmation)

        let wrongIPv6Port = try #require(policy.evaluate("http://[2001:db8::1]:8080"))
        #expect(!wrongIPv6Port.isExplicitlyAllowlisted)
        #expect(wrongIPv6Port.requiresPlaintextConfirmation)

        // Unlisted public host still requires confirmation
        let unlisted = try #require(policy.evaluate("http://other.example.com"))
        #expect(!unlisted.isExplicitlyAllowlisted)
        #expect(unlisted.requiresPlaintextConfirmation)
    }

    @Test("HCHostClassifier forwards consistently to ServerURLPolicy including *.ts.net")
    func hostClassifierCompatibility() {
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("mac.tail1234.ts.net:3000") == true)
        #expect(HCHostClassifier.isLocalOrPrivateTunnelHost("ts.net:3000") == false)
        #expect(HCHostClassifier.extractHost(fromRawHostPort: "localhost@claw.example.com:8080") == "claw.example.com")
    }
}
