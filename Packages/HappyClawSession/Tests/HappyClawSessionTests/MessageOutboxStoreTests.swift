import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing

@Suite("HCMessageOutboxStore persistence")
struct MessageOutboxStoreTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-outbox-session-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Saves, loads, stages attachments, quarantines corrupt manifests, and clears cleanly")
    func roundTripQuarantineAndClear() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let attachment = OutgoingImageAttachment(id: "att-1", data: "YWJj", mimeType: "image/png", fileName: "a.png")
        let refs = try await HCMessageOutboxStore.stageAttachments(for: "cid-1", attachments: [attachment], in: dir)
        #expect(refs.count == 1)

        let item = PendingOutgoingMessage(
            id: "cid-1",
            sessionKey: "ws:1#agent:s1",
            content: "hello",
            attachments: [],
            persistedAttachmentRefs: refs,
            mode: .queue,
            timestamp: "2026-12-27T00:00:00Z",
            createdAt: now,
            isSending: true
        )
        #expect(HCMessageOutboxStore.saveSync([item], in: dir))

        let report = try HCMessageOutboxStore.loadReport(in: dir, now: now.addingTimeInterval(60))
        #expect(!report.hadCorruption)
        #expect(report.items.count == 1)
        #expect(report.items.first?.id == "cid-1")
        #expect(report.items.first?.canAutoRetry == true)

        let loadedAttachments = try await HCMessageOutboxStore.loadAttachments(refs, in: dir)
        #expect(loadedAttachments == [attachment])

        // Corrupt manifest is quarantined instead of blocking subsequent loads.
        try Data("{not-json".utf8).write(to: dir.appendingPathComponent("outbox.json"))
        let corruptReport = try HCMessageOutboxStore.loadReport(in: dir, now: now.addingTimeInterval(120))
        #expect(corruptReport.quarantinedManifest)
        #expect(corruptReport.items.isEmpty)

        HCMessageOutboxStore.clear(in: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test("failureMessage maps structured API codes to user-facing guidance")
    func failureMessageMapping() {
        let dedup = HappyClawAPIError.serverError(status: 409, message: "conflict", code: "DEDUP_CONFLICT")
        #expect(HCMessageOutboxStore.failureMessage(for: dedup).contains("冲突"))
        let sessionReq = HappyClawAPIError.serverError(status: 400, message: "need session", code: "session_required")
        #expect(HCMessageOutboxStore.failureMessage(for: sessionReq).contains("会话"))
    }
}
