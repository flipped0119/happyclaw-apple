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

        // Live Activities and macOS APNs flags fail closed when absent or unexpanded.
        #expect(!HCInfoPlistFlag.isLiveActivitiesBuildEnabled(in: nil))
        #expect(!HCInfoPlistFlag.isLiveActivitiesBuildEnabled(in: ["NSSupportsLiveActivities": "$(HAPPYCLAW_LIVE_ACTIVITIES_ENABLED)"]))
        #expect(!HCInfoPlistFlag.isLiveActivitiesBuildEnabled(in: ["NSSupportsLiveActivities": true, "HappyClawLiveActivitiesEnabled": "NO"]))
        #expect(HCInfoPlistFlag.isLiveActivitiesBuildEnabled(in: ["NSSupportsLiveActivities": true, "HappyClawLiveActivitiesEnabled": "YES"]))
        #expect(HCInfoPlistFlag.isLiveActivitiesFrequentUpdatesEnabled(in: [
            "NSSupportsLiveActivities": true,
            "HappyClawLiveActivitiesEnabled": "YES",
            "NSSupportsLiveActivitiesFrequentUpdates": true,
        ]))
        #expect(!HCInfoPlistFlag.isMacOSAPNsBuildEnabled(in: nil))
        #expect(!HCInfoPlistFlag.isMacOSAPNsBuildEnabled(in: [:]))
        #expect(!HCInfoPlistFlag.isMacOSAPNsBuildEnabled(in: ["HappyClawAPNsEnabled": "$(HAPPYCLAW_MAC_APNS_ENABLED)"]))
        #expect(HCInfoPlistFlag.isMacOSAPNsBuildEnabled(in: ["HappyClawAPNsEnabled": "YES"]))
    }

    @Test("Snapshot v2 separates status/activity/persisted timestamps, bindingTag entityKey, and enforces 65_536 B read cap")
    func snapshotV2DualDomainFreshnessEntityKeyAndBoundedRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HCSystemSnapshotStore(directory: directory)

        let statusAt = Date(timeIntervalSince1970: 1_766_880_000)
        let activityAt = Date(timeIntervalSince1970: 1_766_880_120)
        let persistedAt = Date(timeIntervalSince1970: 1_766_880_200)
        let entityKeyA = HCSystemSnapshotContent.WorkspaceSummary.makeEntityKey(
            accountHash: "096ef27f70ecc78e",
            bindingTag: "cf4c4732fd3b8f8a",
            workspaceJid: "web:main"
        )
        let entityKeyB = HCSystemSnapshotContent.WorkspaceSummary.makeEntityKey(
            accountHash: "096ef27f70ecc78e",
            bindingTag: "1111111122222222",
            workspaceJid: "web:main"
        )
        #expect(entityKeyA.hasPrefix("w:096ef27f:cf4c4732:"))
        #expect(entityKeyA.count == "w:".count + 8 + 1 + 8 + 1 + 12)
        #expect(entityKeyA != entityKeyB)

        let content = HCSystemSnapshotContent(
            accountHash: "096ef27f70ecc78e",
            bindingTag: "cf4c4732fd3b8f8a",
            privacyGeneration: 3,
            connectionStatus: .connected,
            running: 2,
            pending: 1,
            workspaces: [.init(entityKey: entityKeyA, jid: "web:main", name: "Main Workspace", runningCount: 2, pendingCount: 1)],
            pendingItems: [.init(id: "wi-1", kind: "approval", title: "Approve PR", workspaceName: "Main", workspaceEntityKey: entityKeyA, deepLink: "https://evil.example/steal")],
            activeTasks: [.init(id: "t-1", kind: "working", title: String(repeating: "测", count: 40), workspaceName: "Main", workspaceEntityKey: entityKeyA, workflowPhase: "Verify", progressDone: 2, progressTotal: 5, deepLink: "happyclaw://pending", isBackground: true)],
            redactionState: .none
        )
        let snap = HCSystemSnapshot(
            statusUpdatedAt: statusAt,
            activityUpdatedAt: activityAt,
            persistedAt: persistedAt,
            content: content
        )
        try store.write(snap)

        let loaded = try store.read()
        #expect(loaded.schemaVersion == 2)
        #expect(loaded.statusUpdatedAt == statusAt)
        #expect(loaded.activityUpdatedAt == activityAt)
        #expect(loaded.persistedAt == persistedAt)
        #expect(loaded.pendingItems.first?.deepLink == HCSystemSnapshot.fallbackDeepLink)
        #expect((loaded.activeTasks.first?.title.utf8.count ?? 999) <= HCSystemSnapshot.maxDisplayTextUTF8Bytes)
        #expect(store.readForDisplay() == loaded)

        // Unknown redactionState fails closed to .locked.
        let unknownRedactionJSON = Data(#"{"updatedAt":1000,"running":1,"pending":0,"redactionState":"future_secret_mode"}"#.utf8)
        let failClosed = try JSONDecoder().decode(HCSystemSnapshot.self, from: unknownRedactionJSON)
        #expect(failClosed.redactionState == .locked)
        #expect(failClosed.redactWhenLocked == true)

        // Oversized snapshot file (> 65_536 B) throws fileTooLarge on read() and nil on readForDisplay().
        let oversized = Data(repeating: 0x20, count: HCSystemSnapshotStore.maxReadBytes + 1)
        try oversized.write(to: store.snapshotFileURL)
        #expect(throws: HCSystemSnapshotStore.SnapshotReadError.fileTooLarge(limit: HCSystemSnapshotStore.maxReadBytes)) {
            try store.read()
        }
        #expect(store.readForDisplay() == nil)
    }
}
