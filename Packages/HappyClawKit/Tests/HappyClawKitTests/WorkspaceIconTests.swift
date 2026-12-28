import Foundation
import Testing
@testable import HappyClawKit

struct WorkspaceIconTests {
    @Test func decodeAndRoundTrip() throws {
        let cases: [(String, String?)] = [
            ("", nil), (#","icon_emoji":null"#, nil), (#","icon_emoji":"  \n""#, nil),
            (#","iconEmoji":" 👩🏽‍💻 ""#, "👩🏽‍💻"),
            (#","icon_emoji":" 🌱 ","iconEmoji":"🐛""#, "🌱"),
            (#","icon_emoji":null,"iconEmoji":"🐛""#, nil)
        ]
        for (fields, expected) in cases {
            let data = Data(#"{"jid":"w","name":"W","folder":"f"\#(fields)}"#.utf8)
            let ws = try JSONDecoder().decode(WorkspaceGroup.self, from: data)
            #expect(ws.iconEmoji == expected)
            #expect(ws.iconEmojiKnown == (fields.isEmpty ? nil : true))
            #expect(ws.withPinnedAt("now").iconEmoji == expected)
            let copy = try JSONDecoder().decode(WorkspaceGroup.self, from: JSONEncoder().encode(ws))
            #expect(copy == ws)
        }
    }

    @Test func patchAndClear() async throws {
        let url = try #require(URL(string: "https://icon.example"))
        for input in [" 🚀\n", "   ", nil] {
            let transport = StubHTTPTransport { request in
                #expect(request.httpMethod == "PATCH")
                #expect(request.url?.absoluteString == "https://icon.example/api/groups/web%3Afoo%2Fbar")
                let data = try #require(request.httpBody)
                let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(object.count == 1)
                if input == " 🚀\n" {
                    #expect(object["icon_emoji"] as? String == "🚀")
                    return StubHTTPTransport.response(for: request, body: #"{"success":true,"icon_emoji":" ✨ "}"#)
                }
                #expect(object["icon_emoji"] is NSNull)
                return StubHTTPTransport.response(for: request, body: input == nil
                    ? #"{"icon_emoji":null}"# : #"{"iconEmoji":" "}"#)
            }
            let client = HappyClawAPIClient(baseURL: url, sessionToken: "test", transport: transport)
            let value = try await client.updateWorkspaceIcon(jid: "web:foo/bar", iconEmoji: input)
            #expect(value == (input == " 🚀\n" ? "✨" : nil))
        }
    }

    @Test(arguments: [400, 403, 500])
    func rejectsHTTPError(_ status: Int) async throws {
        let transport = StubHTTPTransport { request in
            StubHTTPTransport.response(for: request, status: status, body: #"{"error":"denied"}"#)
        }
        let url = try #require(URL(string: "https://icon.example"))
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "test", transport: transport)
        do {
            _ = try await client.updateWorkspaceIcon(jid: String(status), iconEmoji: nil)
            Issue.record("PATCH should fail")
        } catch HappyClawAPIError.serverError(let code, _, _, _, _) {
            #expect(code == status)
        }
    }

    @Test func missingEchoIsNotAClear() async throws {
        let url = try #require(URL(string: "https://icon.example"))
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "test", transport: StubHTTPTransport {
            StubHTTPTransport.response(for: $0, body: #"{"success":true}"#)
        })
        await #expect(throws: HappyClawAPIError.self) {
            try await client.updateWorkspaceIcon(jid: "w", iconEmoji: nil)
        }
    }
}
