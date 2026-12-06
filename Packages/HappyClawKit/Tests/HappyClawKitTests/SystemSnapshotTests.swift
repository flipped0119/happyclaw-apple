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

        // Live Activities enable when either standalone Live Activities or full System Extensions is enabled
        #expect(!HCInfoPlistFlag.isLiveActivitiesBuildEnabled(in: ["HappyClawLiveActivitiesEnabled": "NO", "HappyClawExtensionsEnabled": "NO"]))
        #expect(HCInfoPlistFlag.isLiveActivitiesBuildEnabled(in: ["HappyClawLiveActivitiesEnabled": "YES", "HappyClawExtensionsEnabled": "NO"]))
        #expect(HCInfoPlistFlag.isLiveActivitiesBuildEnabled(in: ["HappyClawLiveActivitiesEnabled": "NO", "HappyClawExtensionsEnabled": "YES"]))

        // Watch companion stays decoupled from System Extensions when HappyClawWatchEnabled is present
        #expect(!HCInfoPlistFlag.isWatchBuildEnabled(in: ["HappyClawWatchEnabled": "NO", "HappyClawExtensionsEnabled": "YES"]))
        #expect(HCInfoPlistFlag.isWatchBuildEnabled(in: ["HappyClawWatchEnabled": "YES", "HappyClawExtensionsEnabled": "NO"]))
        #expect(HCInfoPlistFlag.isWatchBuildEnabled(in: ["HappyClawExtensionsEnabled": "YES"]))

        // APNs capability flag defaults to true when absent (test bundles) and honors explicit YES/NO
        #expect(HCInfoPlistFlag.isAPNsBuildEnabled(in: nil))
        #expect(HCInfoPlistFlag.isAPNsBuildEnabled(in: [:]))
        #expect(!HCInfoPlistFlag.isAPNsBuildEnabled(in: ["HappyClawAPNsEnabled": "NO"]))
        #expect(!HCInfoPlistFlag.isAPNsBuildEnabled(in: ["HappyClawAPNsEnabled": "$(HAPPYCLAW_APNS_ENABLED)"]))
        #expect(HCInfoPlistFlag.isAPNsBuildEnabled(in: ["HappyClawAPNsEnabled": "YES"]))
    }
}
