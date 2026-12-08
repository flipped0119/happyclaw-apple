import Foundation
import Testing
@testable import HappyClawKit

@Suite("ATS Transport Error Mapping")
struct ConnectionDiagnosticsTests {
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

    @Test("HappyClawAPIClient maps runtime -1022 ATS errors in both direct calls and probeServer")
    func apiClientMapsRuntimeATSFailure() async throws {
        let baseURL = try #require(URL(string: "http://claw.example.com"))
        let transport = StubHTTPTransport { _ in
            throw URLError(.appTransportSecurityRequiresSecureConnection)
        }
        let client = HappyClawAPIClient(baseURL: baseURL, transport: transport, enableResponseCache: false)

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
