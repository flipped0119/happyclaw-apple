import Foundation
import Testing
@testable import HappyClawKit

private final class ATSTransportMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _errorToReturn: Error?

    static var errorToReturn: Error? {
        get { lock.withLock { _errorToReturn } }
        set { lock.withLock { _errorToReturn = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let error = Self.errorToReturn ?? URLError(.appTransportSecurityRequiresSecureConnection)
        client?.urlProtocol(self, didFailWithError: error)
    }

    override func stopLoading() {}
}

@Suite("Connection Diagnostics", .serialized)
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
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://127.0.0.1:3000", errorDescription: "Could not connect to server (-1004)").category == .connectionRefused)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://workstation.ts.net:3000", errorDescription: "The request timed out (-1001)").category == .vpnOrTunnelOff)
        // Public domain containing "10." in hostname must NOT be misclassified as private tunnel.
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://api.v10.example.com", errorDescription: "The request timed out (-1001)").category == .timeout)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "HTTP 403 Cloudflare Access blocked").category == .reverseProxyBlocked)
    }

    @Test("HappyClawAPIError.mapTransportError translates -1022 ATS failures into insecureTransportBlocked")
    func mapTransportErrorTranslatesATS() {
        let fromURLError = HappyClawAPIError.mapTransportError(URLError(.appTransportSecurityRequiresSecureConnection))
        if case HappyClawAPIError.insecureTransportBlocked = fromURLError {
            #expect(fromURLError.localizedDescription == HappyClawAPIError.insecureTransportBlocked.errorDescription)
        } else {
            Issue.record("Expected HappyClawAPIError.insecureTransportBlocked for URLError -1022, got \(fromURLError)")
        }

        let nsATSError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorAppTransportSecurityRequiresSecureConnection,
            userInfo: nil
        )
        let fromNSError = HappyClawAPIError.mapTransportError(nsATSError)
        if case HappyClawAPIError.insecureTransportBlocked = fromNSError {
            // Expected
        } else {
            Issue.record("Expected HappyClawAPIError.insecureTransportBlocked for NSError -1022, got \(fromNSError)")
        }

        let unrelated = HappyClawAPIError.mapTransportError(URLError(.timedOut))
        #expect((unrelated as? URLError)?.code == .timedOut)
    }

    @Test("HappyClawAPIClient maps runtime URLSession -1022 ATS errors in both direct calls and probeServer")
    func apiClientMapsRuntimeATSFailure() async throws {
        let baseURL = try #require(URL(string: "http://claw.example.com"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ATSTransportMockURLProtocol.self]
        ATSTransportMockURLProtocol.errorToReturn = URLError(.appTransportSecurityRequiresSecureConnection)
        defer { ATSTransportMockURLProtocol.errorToReturn = nil }

        let client = HappyClawAPIClient(baseURL: baseURL, session: URLSession(configuration: config), enableResponseCache: false)

        do {
            _ = try await client.authStatus()
            Issue.record("Expected authStatus() to throw HappyClawAPIError.insecureTransportBlocked")
        } catch let error as HappyClawAPIError {
            if case .insecureTransportBlocked = error {
                // Expected
            } else {
                Issue.record("Expected .insecureTransportBlocked, got \(error)")
            }
        }

        let probe = await client.probeServer()
        #expect(!probe.reachable)
        #expect(probe.errorMessage == HappyClawAPIError.insecureTransportBlocked.errorDescription)
    }
}
