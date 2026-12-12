import Foundation
import Testing
@testable import HappyClawKit

@Suite("Error response fallback message")
struct ErrorFallbackMessageTests {
    private func response(_ req: URLRequest, status: Int, body: String, type: String) -> (HTTPURLResponse, Data) {
        let resp = HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!
        return (resp, Data(body.utf8))
    }

    private func message(status: Int, body: String, type: String) async -> String? {
        let transport = StubHTTPTransport()
        transport.responseHandler = { req in self.response(req, status: status, body: body, type: type) }
        let client = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "t.s", transport: transport)
        do {
            _ = try await client.me()
            return nil
        } catch let HappyClawAPIError.serverError(_, message, _, _, _) {
            return message
        } catch {
            return error.localizedDescription
        }
    }

    @Test("A body-less or HTML 404 from the gateway reads as a Chinese explanation, not the bare status phrase")
    func gatewayNotFoundIsExplained() async {
        let html = await message(status: 404, body: "<html><body>404</body></html>", type: "text/html")
        #expect(html == HappyClawAPIClient.fallbackErrorMessage(status: 404))
        #expect(html != HTTPURLResponse.localizedString(forStatusCode: 404))
        #expect(html?.contains("重启") == true)
        let empty = await message(status: 404, body: "", type: "text/plain")
        #expect(empty == HappyClawAPIClient.fallbackErrorMessage(status: 404))
    }

    @Test("Server text still wins over the fallback so route-missing detection keeps working")
    func serverTextIsKept() async {
        #expect(await message(status: 404, body: "404 Not Found", type: "text/plain") == "404 Not Found")
        #expect(await message(status: 404, body: #"{"error":"会话不存在"}"#, type: "application/json") == "会话不存在")
    }

    @Test("Fallback covers the common gateway and server statuses")
    func fallbackTable() {
        for status in [403, 404, 408, 429, 500, 502, 503, 504, 418] {
            let text = HappyClawAPIClient.fallbackErrorMessage(status: status)
            #expect(text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
        }
    }
}
