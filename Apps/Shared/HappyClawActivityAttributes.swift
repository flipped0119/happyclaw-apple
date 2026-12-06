#if os(iOS)
import ActivityKit
import Foundation

struct HappyClawActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var tool: String
        var needsAnswer: Bool
        var result: String?
    }
    var sessionKey: String
    var runID: String
    var workspace: String
    var session: String
    var startedAt: Date
    var deepLink: URL
}
#endif
