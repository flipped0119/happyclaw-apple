import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawSession

@Suite("HappyClawSession FeatureRouter")
@MainActor
struct FeatureRouterTests {
    private struct StubChatDestination: Equatable {
        let sessionKey: String
    }

    private final class StubShellRouter: FeatureRouter {
        private(set) var requestedSessionKeys: [String] = []

        func makeChat(sessionKey: String) -> StubChatDestination {
            requestedSessionKeys.append(sessionKey)
            return StubChatDestination(sessionKey: sessionKey)
        }
    }

    @Test("SessionsFeature opens a chat destination via FeatureRouter.makeChat(sessionKey:) without importing ChatFeature")
    func concreteRouterBuildsChatDestinationForCanonicalSessionKey() {
        let router = StubShellRouter()
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "session-42")

        let destination = router.makeChat(sessionKey: key)

        #expect(destination == StubChatDestination(sessionKey: "web:home#agent:session-42"))
        #expect(router.requestedSessionKeys == ["web:home#agent:session-42"])
    }

    @Test("AnyFeatureRouter erases concrete FeatureRouter implementations and forwards every session key")
    func typeErasedRouterForwardsConcreteRouter() {
        let concrete = StubShellRouter()
        let erased = AnyFeatureRouter(concrete)

        let first = erased.makeChat(sessionKey: "web:home#agent:s1")
        let second = erased.makeChat(sessionKey: "web:work#agent:s2")

        #expect(first == StubChatDestination(sessionKey: "web:home#agent:s1"))
        #expect(second == StubChatDestination(sessionKey: "web:work#agent:s2"))
        #expect(concrete.requestedSessionKeys == ["web:home#agent:s1", "web:work#agent:s2"])
    }

    private struct StubStructRouter: FeatureRouter {
        let prefix: String

        func makeChat(sessionKey: String) -> String {
            "\(prefix):\(sessionKey)"
        }
    }

    private final class CallRecorder {
        var opened: [String] = []
    }

    @Test("AnyFeatureRouter wraps value-type FeatureRouter implementations")
    func typeErasedRouterWrapsStructRouter() {
        let router = AnyFeatureRouter(StubStructRouter(prefix: "sheet"))
        #expect(router.makeChat(sessionKey: "web:home#agent:s3") == "sheet:web:home#agent:s3")
    }

    @Test("AnyFeatureRouter closure initializer routes session keys cleanly")
    func typeErasedClosureRouterRoutesSessionKeys() {
        let recorder = CallRecorder()
        let router = AnyFeatureRouter<String> { sessionKey in
            recorder.opened.append(sessionKey)
            return "chat:\(sessionKey)"
        }

        let result = router.makeChat(sessionKey: "web:main#agent:alpha")
        #expect(result == "chat:web:main#agent:alpha")
        #expect(recorder.opened == ["web:main#agent:alpha"])
    }
}
