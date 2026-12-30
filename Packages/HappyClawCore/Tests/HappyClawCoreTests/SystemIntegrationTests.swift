import Foundation
import Testing
@testable import HappyClawCore

struct SystemIntegrationTests {
    @Test func filesPathsRoundTripAsWorkspaceRelativePaths() throws {
        for (suffix, expected) in [
            ("", ""), ("&path=", ""), ("&path=%20%20", ""), ("&path=/", ""),
            ("&path=%20/src/app/%20", "src/app"), ("&path=README.md", "README.md")
        ] {
            let url = try #require(URL(string: "happyclaw://files?workspace=web:dev" + suffix))
            let route = try #require(HCSystemRoute.parse(url))
            #expect(route == .files(workspace: "web:dev", path: expected))
            #expect(HCSystemRoute.parse(route.url) == route)
        }
    }

    @Test func routeRoundTripsUnicodeAndReservedCharacters() {
        let routes: [HCSystemRoute] = [
            .newTask(workspace: "web:工作区/#?&", prompt: "修复 & 检查\n你好 + %", newSession: true),
            .newTask(workspace: "w", prompt: "", newSession: false),
            .ask(prompt: "总结今天的工作进展", workspace: nil, newSession: false),
            .ask(prompt: "重构 UI", workspace: "web:dev", newSession: true),
            .session(workspace: "web:w", id: "uuid#?/&"),
            .files(workspace: nil, path: ""),
            .files(workspace: "web:dev", path: "src/routes"),
            .tab(.agents),
            .tab(.settings),
            .pending,
        ]
        for route in routes { #expect(HCSystemRoute.parse(route.url) == route) }
        // Verify friendly alias URLs
        #expect(HCSystemRoute.parse(URL(string: "happyclaw://chat?workspace=web:w&session=s1")!) == .session(workspace: "web:w", id: "s1"))
        #expect(HCSystemRoute.parse(URL(string: "happyclaw://chat")!) == .tab(.chat))
        #expect(HCSystemRoute.parse(URL(string: "happyclaw://tab?name=automations")!) == .tab(.automations))
    }
    @Test func rejectsMalformedOrAmbiguousRoutes() {
        for url in [
            "https://new?workspace=w",
            "happyclaw://session?workspace=w",
            "happyclaw://new?workspace=",
            "happyclaw://new?workspace=a&workspace=b",
            "happyclaw://pair?code=123",
            "happyclaw://files?path=../secret",
            "happyclaw://tab/unknown",
        ] {
            #expect(HCSystemRoute.parse(URL(string: url)!) == nil)
        }
        #expect(HCSystemRoute.parse(HCSystemRoute.newTask(workspace: "w", prompt: String(repeating: "a", count: 32_001), newSession: true).url) == nil)
        #expect(HCSystemRoute.parse(HCSystemRoute.ask(prompt: String(repeating: "b", count: 32_001), workspace: nil, newSession: false).url) == nil)
    }
    @Test func keyboardSelectionWrapsAndHandlesChangingResults() {
        #expect(HCKeyboardSelection.move(0, by: -1, count: 4) == 3)
        #expect(HCKeyboardSelection.move(3, by: 1, count: 4) == 0)
        #expect(HCKeyboardSelection.move(8, by: 1, count: 2) == 0)
        #expect(HCKeyboardSelection.move(0, by: 1, count: 0) == 0)
    }
}
