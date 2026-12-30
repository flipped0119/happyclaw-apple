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

extension MessageOutboxStoreTests {
    @Test("A single manifest write carries the owner through retention pruning and directory quarantine")
    func manifestOwnership() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("alice")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let photo = OutgoingImageAttachment(id: "image", data: "YWJj")
        let fresh = PendingOutgoingMessage(
            id: "fresh", sessionKey: "ws#agent:s", content: "new", attachments: [photo],
            mode: .queue, timestamp: "now", createdAt: now, isSending: false
        )
        let stale = PendingOutgoingMessage(
            id: "stale", sessionKey: "ws#agent:s", content: "old", attachments: [],
            mode: .queue, timestamp: "then", createdAt: now.addingTimeInterval(-HCMessageOutboxStore.retentionTTL),
            isSending: false
        )
        typealias Store = HCMessageOutboxStore
        #expect(try Store.inspectManifest(in: dir) == .absent)
        #expect(!Store.hasAnyOutboxOrQuarantine(in: dir))
        try #require(Store.saveSync([fresh], in: dir))
        #expect(try Store.inspectManifest(in: dir) == .header(version: Store.currentVersion, ownerUserId: nil))
        #expect(try Store.load(in: dir, now: now).first?.id == "fresh")
        try #require(Store.saveSync([fresh, stale], in: dir, ownerUserId: "u1"))
        let expected = OutboxManifestInspection.header(version: Store.currentVersion, ownerUserId: "u1")
        #expect(try Store.inspectManifest(in: dir) == expected)
        let report = try Store.loadReport(in: dir, now: now)
        #expect(report.items.map(\.id) == ["fresh"])
        #expect(try Store.inspectManifest(in: dir) == expected)
        let refs = try #require(report.items.first?.persistedAttachmentRefs)
        try Store.quarantineDirectory(in: dir)
        #expect(try Store.inspectManifest(in: dir) == .absent)
        #expect(Store.hasAnyOutboxOrQuarantine(in: dir))
        let siblings = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let isolated = try #require(siblings.first { $0.lastPathComponent.hasPrefix("alice.quarantine-") })
        #expect(try Store.inspectManifest(in: isolated) == expected)
        #expect(try Store.loadAttachmentsSync(refs, in: isolated) == [photo])
    }

    @Test("Inspection distinguishes filesystem errors, malformed headers and future versions")
    func inspectionFailures() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("outbox.json")
        try Data("invalid".utf8).write(to: url)
        #expect(try HCMessageOutboxStore.inspectManifest(in: dir) == .corruptOrUnknownFormat)
        try Data(#"{"version":99}"#.utf8).write(to: url)
        #expect(try HCMessageOutboxStore.inspectManifest(in: dir) == .header(version: 99, ownerUserId: nil))
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try HCMessageOutboxStore.inspectManifest(in: dir) }
    }
}
