import Foundation
import HappyClawKit
import Testing
@testable import HappyClawDemo

struct DemoHubLiveActivityTests {
    let hash = "096ef27f70ecc78e"

    private func register(_ client: HappyClawAPIClient, _ id: APNsDeviceIdentity) async throws -> APNsResponse {
        try await client.registerAPNsDeviceToken("deadbeef", bundleId: "io.happyclaw.ios", environment: "sandbox",
                                                platform: "ios", identity: id, accountHash: hash)
    }

    private func prefs(_ client: HappyClawAPIClient, _ id: APNsDeviceIdentity, hide: Bool) async throws -> APNsResponse {
        try await client.updateAPNsPreferences(id, accountHash: hash, hidePreview: hide,
                                               badge: true, timeSensitive: false, liveActivity: !hide)
    }

    @Test func ownershipAndPrivacy() async throws {
        let hub = DemoHub()
        let client = hub.makeAPIClient()
        let other = HappyClawAPIClient(baseURL: DemoHub.baseURL, sessionToken: "other", transport: hub)
        var id = APNsDeviceIdentity()
        let initial = try await register(client, id)
        #expect(initial.hide_preview == true && initial.privacy_epoch == 1)
        let status = try await client.getAPNsStatus()
        #expect(status?.protocolVersion == 2 && status?.deviceCount == 1)
        await #expect(throws: HappyClawAPIError.self) { try await register(other, id) }
        id.prefsRev = 1
        let full = try await prefs(client, id, hide: false)
        #expect(full.approval_actions_v3 == true)
        let fleet = try await client.fetchAPNsFleet(deviceId: id.deviceId)
        #expect(fleet.fleet?.redacted == false)
        let remaining = try #require(fleet.full_preview_lease_until_ms) - Int64(Date().timeIntervalSince1970 * 1000)
        #expect((604_790_000...604_800_000).contains(remaining))
        let items = try await client.fetchWorkItems()
        let target = try #require(items.first?.id)
        let body = WorkItemNotificationActionRequest(action: .approve, expectedVersion: 1, deviceId: id.deviceId, accountHash: hash)
        let result = try await client.actOnWorkItemFromNotification(id: target, request: body)
        #expect(result.item.id == target)
        await #expect(throws: HappyClawAPIError.self) { try await client.actOnWorkItemFromNotification(id: target, request: body) }
        id.prefsRev = 2
        let locked = try await prefs(client, id, hide: true)
        #expect(locked.privacy_epoch == 2 && locked.full_preview_lease_until_ms == nil)
        id.prefsRev = 1
        let stale = try await prefs(client, id, hide: false)
        #expect(stale.ignored == true && stale.hide_preview == true && stale.live_activity_enabled == false)
        #expect(await client.sendTestAPNsPush().delivered)
        let old = id
        id.ownerEpoch += 1
        await #expect(throws: HappyClawAPIError.self) { try await prefs(other, id, hide: false) }
        let switched = try await register(other, id)
        #expect(switched.session_tag != initial.session_tag)
        try await client.unregisterAPNsDeviceToken("deadbeef", deviceId: id.deviceId)
        #expect(await other.sendTestAPNsPush().delivered)
        try await other.unregisterAPNsDeviceToken("deadbeef", deviceId: id.deviceId)
        #expect(await other.sendTestAPNsPush().delivered == false)
        await #expect(throws: HappyClawAPIError.self) { try await register(client, old) }
    }

    @Test func tokenFences() async throws {
        let client = DemoHub().makeAPIClient()
        var id = APNsDeviceIdentity()
        _ = try await register(client, id)
        id.startTokenSeq = 5
        #expect(try await client.updateLiveActivity(id, change: .start("abc")).ignored == false)
        #expect(try await client.updateLiveActivity(id, change: .start("")).ignored == true)
        id.startTokenSeq += 1
        #expect(try await client.updateLiveActivity(id, change: .start("")).ignored == false)
        id.activityTokenSeq = 7
        #expect(try await client.updateLiveActivity(id, change: .token(id: "a", generation: 1, token: "aa")).ignored == false)
        id.activityTokenSeq = 1
        #expect(try await client.updateLiveActivity(id, change: .token(id: "b", generation: 2, token: "bb")).ignored == false)
        id.activityTokenSeq = 99
        #expect(try await client.updateLiveActivity(id, change: .ended(id: "a", generation: 1)).ignored == true)
        #expect(try await client.updateLiveActivity(id, change: .ended(id: "b", generation: 1)).ignored == true)
        id.activityTokenSeq = 2
        #expect(try await client.updateLiveActivity(id, change: .token(id: "b", generation: 2, token: "cc")).ignored == false)
        #expect(try await client.updateLiveActivity(id, change: .token(id: "b", generation: 2, token: "dd")).ignored == true)
        #expect(try await client.updateLiveActivity(id, change: .ended(id: "b", generation: 2)).ignored == false)
    }
}
