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

    @Test("5.2: redactWhenLocked strips sensitive session and workspace names while preserving counts")
    func lockedSnapshotRedactsSessionTitlesAndKeepsCounts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HCSystemSnapshotStore(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let raw = HCSystemSnapshot(
            updatedAt: now,
            running: 4,
            pending: 3,
            recent: [
                .init(workspace: "web:secret", workspaceName: "机密项目", session: "s1", name: "财务审计结论"),
            ]
        )
        let lockState = HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: nil)
        let persisted = raw.redactedForPersistence(isLocked: true, appLock: lockState)
        #expect(persisted.redactWhenLocked == true)
        #expect(persisted.running == 4)
        #expect(persisted.pending == 3)
        #expect(persisted.recent.isEmpty)
        #expect(persisted.appLock == lockState)
        #expect(persisted.shouldRedactSensitiveContent(at: now) == true)
        #expect(persisted.visibleRecentSessions(at: now).isEmpty)

        try store.write(persisted)
        let json = try String(contentsOf: directory.appendingPathComponent("system-snapshot.json"), encoding: .utf8)
        #expect(!json.contains("机密项目"))
        #expect(!json.contains("财务审计结论"))
        #expect(json.contains("\"redactWhenLocked\":true"))

        let decoded = try store.read()
        #expect(decoded == persisted)

        // When App Lock is disabled and unlocked, recent sessions remain visible.
        let unlocked = raw.redactedForPersistence(isLocked: false, appLock: HCAppLockState(enabled: false))
        #expect(unlocked.redactWhenLocked == false)
        #expect(unlocked.visibleRecentSessions(at: now).count == 1)
        #expect(unlocked.shouldRedactSensitiveContent(at: now) == false)

        // Defense-in-depth: even if a snapshot had redactWhenLocked=false with an elapsed appLock grace window,
        // widget rendering still redacts sensitive titles.
        let elapsedLockSnapshot = HCSystemSnapshot(
            updatedAt: now,
            running: 1,
            pending: 2,
            recent: raw.recent,
            redactWhenLocked: false,
            appLock: HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: now.addingTimeInterval(-120))
        )
        #expect(elapsedLockSnapshot.shouldRedactSensitiveContent(at: now) == true)
        #expect(elapsedLockSnapshot.visibleRecentSessions(at: now).isEmpty)
    }

    @Test("Legacy HCSystemSnapshot JSON without redactWhenLocked/appLock decodes cleanly")
    func legacySnapshotDecodesBackwardCompatibly() throws {
        let legacyJSON = """
        {"updatedAt":1000,"running":2,"pending":1,"recent":[{"workspace":"web:a","workspaceName":"A","session":"1","name":"S1"}]}
        """
        let decoded = try JSONDecoder().decode(HCSystemSnapshot.self, from: Data(legacyJSON.utf8))
        #expect(decoded.running == 2)
        #expect(decoded.pending == 1)
        #expect(decoded.recent.count == 1)
        #expect(decoded.redactWhenLocked == false)
        #expect(decoded.appLock == nil)
    }

    @Test func missingSnapshotIsAnExplicitReadError() {
        #expect(throws: (any Error).self) {
            try HCSystemSnapshotStore(directory: URL(fileURLWithPath: "/tmp/nonexistent-\(UUID())")).read()
        }
    }

    @Test func infoPlistCapabilityFlagsNormalizeStringsBoolsAndUnexpandedVariables() {
        #expect(!HCInfoPlistFlag.isEnabled("Flag", in: nil))
        #expect(!HCInfoPlistFlag.isEnabled("Flag", in: [:]))
        #expect(!HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": ""]))
        #expect(!HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": "NO"]))
        #expect(!HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": "false"]))
        #expect(!HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": "0"]))
        #expect(!HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": "$(HAPPYCLAW_FLAG)"]))
        #expect(!HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": false]))

        #expect(HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": "YES"]))
        #expect(HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": " yes \n"]))
        #expect(HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": "true"]))
        #expect(HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": "1"]))
        #expect(HCInfoPlistFlag.isEnabled("Flag", in: ["Flag": true]))

        // APNs capability flag defaults to true when absent (test bundles) and honors explicit YES/NO
        #expect(HCInfoPlistFlag.isAPNsBuildEnabled(in: nil))
        #expect(HCInfoPlistFlag.isAPNsBuildEnabled(in: [:]))
        #expect(!HCInfoPlistFlag.isAPNsBuildEnabled(in: ["HappyClawAPNsEnabled": "NO"]))
        #expect(!HCInfoPlistFlag.isAPNsBuildEnabled(in: ["HappyClawAPNsEnabled": "$(HAPPYCLAW_APNS_ENABLED)"]))
        #expect(HCInfoPlistFlag.isAPNsBuildEnabled(in: ["HappyClawAPNsEnabled": "YES"]))
    }
}
