import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension AppStore {
    var readAnchorsDefaultsKey: String {
        ReadAnchorCoordinator.readAnchorsDefaultsKey(for: self)
    }

    static func discardLegacyReadAnchors(in defaults: UserDefaults) {
        ReadAnchorCoordinator.discardLegacyReadAnchors(in: defaults)
    }

    static func loadLastReadAnchors(from defaults: UserDefaults, key: String) -> [String: StoredReadAnchor] {
        ReadAnchorCoordinator.loadLastReadAnchors(from: defaults, key: key)
    }

    static let readAnchorRefreshInterval: TimeInterval = ReadAnchorCoordinator.readAnchorRefreshInterval

    public func rememberReadAnchor(_ messageId: String?, for sessionKey: String, now: Date = Date()) {
        ReadAnchorCoordinator.rememberReadAnchor(messageId, for: sessionKey, now: now, store: self)
    }

    public func initialScrollPlacement(for sessionKey: String) -> HCChatScrollPolicy.InitialPlacement {
        ReadAnchorCoordinator.initialScrollPlacement(for: sessionKey, store: self)
    }

    func trimLastReadAnchors() {
        ReadAnchorCoordinator.trimLastReadAnchors(store: self)
    }

    func saveLastReadAnchors() {
        ReadAnchorCoordinator.saveLastReadAnchors(store: self)
    }

    func clearLastReadAnchors() {
        ReadAnchorCoordinator.clearLastReadAnchors(store: self)
    }
}
