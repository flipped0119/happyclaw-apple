import Foundation
import Testing
@testable import HappyClawCore

struct WebRouteTests {
    @Test func joinsServerURLAndRoute() {
        #expect(HCWebRoute.skills.url(serverURLString: "https://claw.example.com")?.absoluteString
            == "https://claw.example.com/capabilities/skills")
        #expect(HCWebRoute.usage.url(serverURLString: "https://claw.example.com/")?.absoluteString
            == "https://claw.example.com/usage")
    }

    @Test func keepsBasePathAndPort() {
        #expect(HCWebRoute.monitor.url(serverURLString: "http://claw.example.com:3000/happyclaw//")?.absoluteString
            == "http://claw.example.com:3000/happyclaw/monitor")
    }

    @Test func encodesQueryItems() {
        let url = HCWebRoute.memory(workspaceJid: "web:a b&c", itemId: "wmi_1").url(serverURLString: "https://claw.example.com")
        let components = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        #expect(components?.path == "/memory")
        #expect(components?.queryItems == [
            URLQueryItem(name: "workspace", value: "web:a b&c"),
            URLQueryItem(name: "item", value: "wmi_1"),
        ])
        #expect(HCWebRoute.imBindings.url(serverURLString: "https://claw.example.com")?.absoluteString
            == "https://claw.example.com/settings?tab=my-channels&view=bindings")
    }

    @Test func encodesPathSegments() {
        #expect(HCWebRoute.automation(id: "a/b c").url(serverURLString: "https://claw.example.com")?.absoluteString
            == "https://claw.example.com/automations/a%2Fb%20c")
    }

    @Test func rejectsMissingOrNonWebServer() {
        #expect(HCWebRoute.billing.url(serverURLString: "") == nil)
        #expect(HCWebRoute.billing.url(serverURLString: "   ") == nil)
        #expect(HCWebRoute.billing.url(serverURLString: "demo://local") == nil)
        #expect(HCWebRoute.billing.url(serverURLString: "claw.example.com") == nil)
    }

    @Test func marksRoutesWithoutDeepLinkAsApproximate() {
        #expect(HCWebRoute.newWorkspace.isApproximate)
        #expect(HCWebRoute.workspaceSettings(folder: "main").isApproximate)
        #expect(!HCWebRoute.agent(id: "p1").isApproximate)
        #expect(HCWebRoute.agent(id: "p1").url(serverURLString: "https://claw.example.com")?.absoluteString
            == "https://claw.example.com/agent-profiles?agent=p1")
    }
}
