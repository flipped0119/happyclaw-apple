import Foundation
import Testing
@testable import HappyClawKit

struct MemoryDreamMutationTests {
    private func client(_ method: String, _ tail: String, _ json: String, status: Int = 200,
                        body: String? = nil) -> HappyClawAPIClient {
        let transport = StubHTTPTransport()
        transport.handler = { request in
            #expect(request.httpMethod == method)
            #expect(request.url?.path.removingPercentEncoding == "/api/memory/workspaces/web:w/dream/" + tail)
            if let body {
                let actual = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? NSDictionary
                let expected = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? NSDictionary
                #expect(actual == expected)
            }
            return StubHTTPTransport.response(for: request, status: status, data: Data(json.utf8))
        }
        return HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "fixture", transport: transport)
    }

    @Test func sparsePatchAndBareConfig() async throws {
        let wrapped = client("PATCH", "config", #"{"config":{"enabled":true}}"#, body: #"{"enabled":true}"#)
        let config = try await wrapped.updateMemoryDreamConfig(workspaceJid: "web:w", enabled: true)
        #expect(config.enabled)
        let bare = client("PATCH", "config", #"{"mode":"auto"}"#, body: #"{"mode":"auto"}"#)
        let result = try await bare.updateMemoryDreamConfig(workspaceJid: "web:w", mode: .auto)
        #expect(result.mode == .auto)
    }

    @Test func resilientDryRunAndBlocked() async throws {
        let preview = client("POST", "run", """
        {"skipped":false,"run":{"id":"r","status":"dry_run","operations":[
          null,{},{"op":"update","item_id":"i","before_content":"旧","sourceMessageIds":["m"],
          "evidence":[{},{"message_id":"m","quote":"原话"}]},{"op":"future"}]}}
        """, body: #"{"dryRun":true,"force":true,"allowHighChurn":false}"#)
        let result = try await preview.runMemoryDream(workspaceJid: "web:w", dryRun: true)
        let operations = try #require(result.run?.operations)
        #expect(operations.map(\.op) == [.update, .unknown])
        #expect(operations.first?.itemId == "i")
        #expect(operations.first?.beforeContent == "旧")
        #expect(operations.first?.sourceMessageIds == ["m"])
        #expect(operations.first?.evidence == [.init(messageId: "m", quote: "原话")])
        let blocked = client("POST", "run", #"{"skipped":false,"run":{"id":"r","status":"blocked","reason":"保护","stats":{"circuitBroken":true}}}"#)
        let run = try await blocked.runMemoryDream(workspaceJid: "web:w").run
        #expect(run?.status == .blocked)
        #expect(run?.stats?.circuitBroken == true)
        #expect(run?.operations == [])
    }

    @Test func missingMutationFieldsUseDefaults() throws {
        let decoder = JSONDecoder()
        let data = Data("""
        {"run":{"id":"r","operations":[{"op":"create","evidence":[{"quote":"原话"},{"messageId":"m"}]}]}}
        """.utf8)
        let result = try decoder.decode(MemoryDreamRunResult.self, from: data)
        #expect(!result.skipped)
        #expect(result.run?.operations.first?.evidence == [.init(messageId: "", quote: "原话")])
        let undo = try decoder.decode(MemoryDreamUndoResult.self, from: data)
        #expect(undo.restoredCount == 0)
    }

    @Test func undoAndServerErrorEnvelope() async throws {
        let ok = client("POST", "runs/r/undo", #"{"run":{"id":"r","undoState":"undone"},"restoredCount":3}"#)
        let result = try await ok.undoMemoryDreamRun(workspaceJid: "web:w", runId: "r")
        #expect(result.restoredCount == 3)
        #expect(result.run.undoState == .undone)
        let bad = client("POST", "runs/r/undo", #"{"error":"undo_conflict","message":"人工编辑"}"#, status: 409)
        do {
            _ = try await bad.undoMemoryDreamRun(workspaceJid: "web:w", runId: "r")
            Issue.record("Expected conflict")
        } catch {
            #expect(MemoryDreamActionError.from(error) == .undoConflict(message: "人工编辑"))
        }
        let code = HappyClawAPIError.serverError(status: 422, message: "模型", code: "model_unavailable")
        #expect(MemoryDreamActionError.from(code) == .modelUnavailable(message: "模型"))
        let extra = HappyClawAPIError.serverError(status: 409, message: "运行中", code: nil, extra: ["error": .string("already_running")])
        #expect(MemoryDreamActionError.from(extra) == .alreadyRunning(message: "运行中"))
    }

    @Test func droppedOperationsCountAndUnacknowledgedConfigPatch() async throws {
        let preview = client("POST", "run", """
        {"skipped":false,"run":{"id":"p","status":"dry_run","operations":[null,{"bad":true}]}}
        """)
        let run = try #require(try await preview.runMemoryDream(workspaceJid: "web:w", dryRun: true).run)
        #expect(run.operations.isEmpty)
        #expect(run.droppedOperationsCount == 2)
        #expect(!run.hasMalformedOperations)

        let malformedContainer = client("POST", "run", """
        {"skipped":false,"run":{"id":"p2","status":"dry_run","operations":{}}}
        """)
        let badRun = try #require(try await malformedContainer.runMemoryDream(workspaceJid: "web:w", dryRun: true).run)
        #expect(badRun.operations.isEmpty)
        #expect(badRun.hasMalformedOperations)
        #expect(badRun.hasOperationsField)

        let omittedDetails = client("POST", "run", #"{"skipped":false,"run":{"id":"p3","status":"dry_run","stats":{"sessionsScanned":4}}}"#)
        let sparseRun = try #require(try await omittedDetails.runMemoryDream(workspaceJid: "web:w", dryRun: true).run)
        #expect(!sparseRun.hasOperationsField && sparseRun.stats?.hasProposedField == false)
        // Encoding/decoding round trip preserves sparse/incomplete preview metadata.
        let roundTrippedSparse = try JSONDecoder().decode(MemoryDreamRunRecord.self, from: JSONEncoder().encode(sparseRun))
        #expect(!roundTrippedSparse.hasOperationsField && roundTrippedSparse.stats?.hasProposedField == false)
        let roundTrippedBad = try JSONDecoder().decode(MemoryDreamRunRecord.self, from: JSONEncoder().encode(badRun))
        #expect(!roundTrippedBad.hasOperationsField && roundTrippedBad.hasMalformedOperations)

        // Mixed valid + dropped operations preserve BOTH valid operations and dropped count across Codable round trips.
        let mixedPreview = client("POST", "run", """
        {"skipped":false,"run":{"id":"p4","status":"dry_run","stats":{"proposed":0},"operations":[{"op":"create","title":"ok"},{"bad":true}]}}
        """)
        let mixedRun = try #require(try await mixedPreview.runMemoryDream(workspaceJid: "web:w", dryRun: true).run)
        let roundTrippedMixed = try JSONDecoder().decode(MemoryDreamRunRecord.self, from: JSONEncoder().encode(mixedRun))
        #expect(roundTrippedMixed.operations.count == 1)
        #expect(roundTrippedMixed.droppedOperationsCount == 1)
        #expect(roundTrippedMixed.hasOperationsField)

        for unacked in ["{}", #"{"success":false}"#, #"{"success":false,"config":{"enabled":true}}"#, #"{"enabled":false}"#] {
            let api = client("PATCH", "config", unacked)
            await #expect(throws: HappyClawAPIError.self) {
                _ = try await api.updateMemoryDreamConfig(workspaceJid: "web:w", enabled: true)
            }
        }
    }
}
