import Foundation
import Testing
@testable import HappyClawCore

struct SystemIntegrationTests {
    @Test func routeRoundTripsUnicodeAndReservedCharacters() {
        let routes: [HCSystemRoute] = [
            .newTask(workspace: "web:工作区/#?&", prompt: "修复 & 检查\n你好 + %", newSession: true),
            .newTask(workspace: "w", prompt: "", newSession: false),
            .session(workspace: "web:w", id: "uuid#?/&"), .pending
        ]
        for route in routes { #expect(HCSystemRoute.parse(route.url) == route) }
    }
    @Test func rejectsMalformedOrAmbiguousRoutes() {
        for url in ["https://new?workspace=w", "happyclaw://session?workspace=w", "happyclaw://new?workspace=", "happyclaw://new?workspace=a&workspace=b", "happyclaw://pair?code=123"] {
            #expect(HCSystemRoute.parse(URL(string: url)!) == nil)
        }
        #expect(HCSystemRoute.parse(HCSystemRoute.newTask(workspace: "w", prompt: String(repeating: "a", count: 32_001), newSession: true).url) == nil)
    }
    @Test func keyboardSelectionWrapsAndHandlesChangingResults() {
        #expect(HCKeyboardSelection.move(0, by: -1, count: 4) == 3)
        #expect(HCKeyboardSelection.move(3, by: 1, count: 4) == 0)
        #expect(HCKeyboardSelection.move(8, by: 1, count: 2) == 0)
        #expect(HCKeyboardSelection.move(0, by: 1, count: 0) == 0)
    }
}
