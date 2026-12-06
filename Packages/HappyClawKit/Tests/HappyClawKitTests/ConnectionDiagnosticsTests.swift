import Foundation
import Testing
@testable import HappyClawKit

@Suite("Connection Diagnostics")
struct ConnectionDiagnosticsTests {
    @Test("HCConnectionDiagnosticAdvice classifies TLS, Tailscale/VPN timeout, DNS, connection refused, and WAF errors without misclassifying public domains")
    func connectionDiagnosticsClassification() {
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "SSL certificate untrusted (-1202)").category == .tlsCertificate)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://mac.ts.net:3000", errorDescription: "Cannot find host (-1003)").category == .dnsUnreachable)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://127.0.0.1:3000", errorDescription: "Could not connect to server (-1004)").category == .connectionRefused)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://workstation.ts.net:3000", errorDescription: "The request timed out (-1001)").category == .vpnOrTunnelOff)
        // Public domain containing "10." in hostname must NOT be misclassified as private tunnel.
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://api.v10.example.com", errorDescription: "The request timed out (-1001)").category == .timeout)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "HTTP 403 Cloudflare Access blocked").category == .reverseProxyBlocked)
    }
}
