import Foundation
import HappyClawCore
import HappyClawKit

extension AppStore {
    /// Demo sessions keep reading positions in memory; DEBUG `--demo-persist-read-anchors` persists them for UI tests.
    var persistsReadAnchors: Bool {
        #if DEBUG
        persistsSessionState || ProcessInfo.processInfo.arguments.contains("--demo-persist-read-anchors")
        #else
        persistsSessionState
        #endif
    }
    func ephemeralReadAnchors() -> [String: StoredReadAnchor] {
        persistsReadAnchors ? Self.loadLastReadAnchors(from: userDefaults, key: readAnchorsDefaultsKey) : [:]
    }
}
