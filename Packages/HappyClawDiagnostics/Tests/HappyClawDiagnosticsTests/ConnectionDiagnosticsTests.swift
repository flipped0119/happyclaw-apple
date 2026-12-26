import Foundation
import Testing
import HappyClawKit
@testable import HappyClawDiagnostics

@Suite("Connection Diagnostics")
struct ConnectionDiagnosticsTests {
    @Test("HCConnectionDiagnosticAdvice classifies ATS, TLS, Tailscale/VPN timeout, DNS, connection refused, and WAF errors without misclassifying public domains")
    func connectionDiagnosticsClassification() {
        let atsAdvice = HCConnectionDiagnosticAdvice.diagnose(
            serverURL: "http://claw.example.com",
            errorDescription: "The resource could not be loaded because the App Transport Security policy requires the use of a secure connection. (-1022)"
        )
        #expect(atsAdvice.category == .insecureTransportBlocked)

        let mappedAdvice = HCConnectionDiagnosticAdvice.diagnose(
            serverURL: "http://claw.example.com",
            errorDescription: HappyClawAPIError.insecureTransportBlocked.errorDescription ?? ""
        )
        #expect(mappedAdvice.category == .insecureTransportBlocked)

        let migrationAdvice = HCConnectionDiagnosticAdvice.diagnose(
            serverURL: "http://nas.lan:3000",
            errorDescription: HappyClawAPIError.savedPlaintextMigrationMessage
        )
        #expect(migrationAdvice.category == .insecureTransportBlocked)

        // Structured Error overload classifies typed ATS errors directly without string heuristics.
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://claw.example.com", error: HappyClawAPIError.insecureTransportBlocked).category == .insecureTransportBlocked)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://claw.example.com", error: URLError(.appTransportSecurityRequiresSecureConnection)).category == .insecureTransportBlocked)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://claw.example.com", error: NSError(domain: NSURLErrorDomain, code: NSURLErrorAppTransportSecurityRequiresSecureConnection)).category == .insecureTransportBlocked)

        // Unrelated text containing "-1022" digits (e.g. a request trace ID) must NOT misclassify as ATS.
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "HTTP 500 trace-10229 upstream error").category == .unknown)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://claw.example.com", errorDescription: "Error Domain=NSURLErrorDomain Code=-1022").category == .insecureTransportBlocked)

        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "SSL certificate untrusted (-1202)").category == .tlsCertificate)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://mac.ts.net:3000", errorDescription: "Cannot find host (-1003)").category == .dnsUnreachable)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "Cannot find host (-1003)").category == .dnsUnreachable)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://127.0.0.1:3000", errorDescription: "Could not connect to server (-1004)").category == .connectionRefused)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://workstation.ts.net:3000", errorDescription: "The request timed out (-1001)").category == .vpnOrTunnelOff)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://10.0.0.5:3000", errorDescription: "The request timed out (-1001)").category == .vpnOrTunnelOff)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://172.16.1.5:3000", errorDescription: "The request timed out (-1001)").category == .vpnOrTunnelOff)
        // Public domain containing "10." in hostname must NOT be misclassified as private tunnel.
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://api.v10.example.com", errorDescription: "The request timed out (-1001)").category == .timeout)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "HTTP 403 Cloudflare Access blocked").category == .reverseProxyBlocked)

        let pairCodeError = HappyClawAPIError.serverError(
            status: 400,
            message: "配对码无效或已过期，请在网页端重新生成二维码",
            code: HappyClawErrorCode.pairCodeInvalid.rawValue
        )
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", error: pairCodeError).category == .pairCodeInvalid)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "配对码无效或已过期，请在网页端重新生成二维码").category == .pairCodeInvalid)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "配对码已被使用，请重新生成").category == .pairCodeInvalid)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "PAIR_CODE_INVALID").category == .pairCodeInvalid)

        let pairOriginError = HappyClawAPIError.serverError(
            status: 400,
            message: "This address is not allowed for pairing",
            code: HappyClawErrorCode.pairOriginNotAllowed.rawValue
        )
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", error: pairOriginError).category == .reverseProxyBlocked)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "PAIR_ORIGIN_NOT_ALLOWED").category == .reverseProxyBlocked)
    }
}
