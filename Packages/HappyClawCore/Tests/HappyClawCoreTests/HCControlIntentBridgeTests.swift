import Foundation
import Testing
@testable import HappyClawCore

@Suite("ControlIntentBridge & SystemRoute.voiceAsk")
struct HCControlIntentBridgeTests {
    @Test("HCSystemRoute.voiceAsk round-trips with and without workspace and supports alias")
    func voiceAskRouteParsingAndSerialization() throws {
        let defaultRoute = HCSystemRoute.voiceAsk(workspace: nil)
        #expect(defaultRoute.url.absoluteString == "happyclaw://voice-ask")
        #expect(HCSystemRoute.parse(defaultRoute.url) == defaultRoute)

        let scopedRoute = HCSystemRoute.voiceAsk(workspace: "web:dev/工作区")
        #expect(HCSystemRoute.parse(scopedRoute.url) == scopedRoute)

        let aliasURL = try #require(URL(string: "happyclaw://voiceask?workspace=web:home"))
        #expect(HCSystemRoute.parse(aliasURL) == .voiceAsk(workspace: "web:home"))

        let blankWorkspaceURL = try #require(URL(string: "happyclaw://voice-ask?workspace=%20%20"))
        #expect(HCSystemRoute.parse(blankWorkspaceURL) == .voiceAsk(workspace: nil))

        let tooLongWorkspace = String(repeating: "w", count: 257)
        let oversizedURL = HCSystemRoute.voiceAsk(workspace: tooLongWorkspace).url
        #expect(HCSystemRoute.parse(oversizedURL) == nil)
    }

    @Test("HCSystemRouteTrigger enforces source, TTL expiration, and sessionUUID binding")
    func systemRouteTriggerValidation() {
        let base = Date(timeIntervalSinceReferenceDate: 1_000)
        let sessionA = UUID()
        let sessionB = UUID()

        let trusted = HCSystemRouteTrigger.trustedAppIntent(now: base, ttl: 15, sessionUUID: sessionA)
        #expect(trusted.source == .trustedAppIntent)
        #expect(trusted.isValid(at: Date(timeIntervalSinceReferenceDate: 1_014.5)))
        #expect(trusted.allowsAutoVoiceActivation(at: Date(timeIntervalSinceReferenceDate: 1_014.5), sessionUUID: sessionA))
        #expect(!trusted.allowsAutoVoiceActivation(at: Date(timeIntervalSinceReferenceDate: 1_014.5), sessionUUID: sessionB))
        #expect(!trusted.allowsAutoVoiceActivation(at: Date(timeIntervalSinceReferenceDate: 1_014.5), sessionUUID: nil))

        // Exact expiration boundary is fail-closed.
        let atBoundary = Date(timeIntervalSinceReferenceDate: 1_015)
        #expect(trusted.isExpired(at: atBoundary))
        #expect(!trusted.isValid(at: atBoundary))
        #expect(!trusted.allowsAutoVoiceActivation(at: atBoundary, sessionUUID: sessionA))

        // External URL trigger never enables automatic voice activation even before expiration.
        let external = HCSystemRouteTrigger.externalURL(now: base, ttl: 15, sessionUUID: sessionA)
        #expect(external.isValid(at: base))
        #expect(!external.allowsAutoVoiceActivation(at: base, sessionUUID: sessionA))

        // Binding an unbound trigger pins it once without overwriting an existing binding.
        let unbound = HCSystemRouteTrigger.trustedAppIntent(now: base, ttl: 15)
        #expect(unbound.matchesSession(sessionA))
        let boundToA = unbound.binding(to: sessionA)
        #expect(boundToA.sessionUUID == sessionA)
        #expect(boundToA.binding(to: sessionB).sessionUUID == sessionA)
    }

    @Test("HCControlIntentBridge throws when unregistered, dispatches when registered, and respects unregister token")
    @MainActor
    func controlIntentBridgeLifecycle() async throws {
        let bridge = HCControlIntentBridge()
        let trigger = HCSystemRouteTrigger.trustedAppIntent(
            now: Date(timeIntervalSinceReferenceDate: 5_000),
            ttl: 15
        )

        #expect(!bridge.isDispatcherRegistered)
        await #expect(throws: HCControlIntentError.hostAppDispatcherUnavailable) {
            try await bridge.dispatch(route: .voiceAsk(workspace: nil), trigger: trigger)
        }

        var received: [(HCSystemRoute, HCSystemRouteTrigger)] = []
        let firstToken = bridge.registerDispatcher { route, incomingTrigger in
            received.append((route, incomingTrigger))
        }
        #expect(bridge.isDispatcherRegistered)

        try await bridge.dispatch(route: .voiceAsk(workspace: "web:home"), trigger: trigger)
        #expect(received.count == 1)
        #expect(received[0].0 == .voiceAsk(workspace: "web:home"))
        #expect(received[0].1 == trigger)

        // Replacing the dispatcher means unregistering the stale token must not clear the new registration.
        var secondCount = 0
        let secondToken = bridge.registerDispatcher { _, _ in
            secondCount += 1
        }
        bridge.unregisterDispatcher(token: firstToken)
        #expect(bridge.isDispatcherRegistered)
        try await bridge.dispatch(route: .pending, trigger: trigger)
        #expect(secondCount == 1)

        // Unregistering with the active token clears the dispatcher.
        bridge.unregisterDispatcher(token: secondToken)
        #expect(!bridge.isDispatcherRegistered)
        await #expect(throws: HCControlIntentError.hostAppDispatcherUnavailable) {
            try await bridge.dispatch(route: .pending, trigger: trigger)
        }
    }
}
