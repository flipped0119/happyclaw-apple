import Foundation
import Testing
@testable import HappyClawKit

struct SystemSnapshotTests {
    @Test func fileRoundTripAndLogoutReplacementContainNoCredentials() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HCSystemSnapshotStore(directory: directory)
        let snapshot = HCSystemSnapshot(running: 3, pending: 2, recent: (0..<8).map {
            .init(workspace: "web:w", workspaceName: "项目", session: "\($0)", name: "会话 \($0)")
        })
        try store.write(snapshot)
        let loaded = try store.read()
        #expect(loaded == snapshot)
        #expect(loaded.recent.count == 5)
        let json = try String(contentsOf: directory.appendingPathComponent("system-snapshot.json"), encoding: .utf8)
        #expect(!json.contains("sessionToken"))
        try store.write(HCSystemSnapshot())
        #expect(try store.read().recent.isEmpty)
    }
    @Test func missingSnapshotIsAnExplicitReadError() {
        #expect(throws: (any Error).self) {
            try HCSystemSnapshotStore(directory: URL(fileURLWithPath: "/tmp/nonexistent-\(UUID())")).read()
        }
    }
}
